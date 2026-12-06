;;; (schevana services allocation) — what the heap does: the allocation
;;; clock, which the profiler reads around each of its spans; a log of
;;; every collection: when it ran and how long, what each generation held
;;; before and after, how long it had been held off, and what was running
;;; when it was asked for; and the tap, which samples the stack to tell
;;; which procedures allocate; the census, which counts the live heap by
;;; kind and by owner; the hours, a row a minute of what it holds; the
;;; counts of how often each line of a library runs; and the probe, which
;;; runs one piece of code for exactly what it allocates.
;;;
;;;   (allocation-clock)               bytes allocated so far
;;;   (allocation-collections)         the collections kept, the newest first
;;;   (allocation-collection)          all that is known of the last one
;;;   (allocation-collection seq)      and of the one named
;;;   (allocation-record! #t)          starts the tap; #f stops it
;;;   (allocation-report)              the procedures that allocate most
;;;   (allocation-places)              the same as data, every one
;;;   (allocation-paths)               the tree of call paths
;;;   (allocation-sampled)             the recording's numbers
;;;   (allocation-clear!)              forgets the samples
;;;   (allocation-census!)             counts the live heap now
;;;   (allocation-census-mark!)        keeps it, to compare the next with
;;;   (allocation-census-grown)        what grew since the mark
;;;   (allocation-hours 4)             generation 4 over two days
;;;   (allocation-hours-slope 4)       how fast it grows, bytes a day
;;;   (allocation-count-library! '(schevana desktop taskbar) #t)
;;;                                    counts how often its lines run
;;;   (allocation-line-counts '(schevana desktop taskbar))
;;;                                    how often each line ran
;;;   (allocation-probe-draw 'taskbar 20)
;;;                                    what one draw allocates, at least
;;;
;;; A collection is logged from the collect-request handler, the
;;; profiler's ((schevana services profile)), so the log goes with the
;;; profiler: off, nothing is logged. The handler runs on whichever thread
;;; Chez picks, while every other thread is stopped, so a row is written
;;; there, into rings made once: writing one allocates nothing. A request
;;; that the collector holds off (a frame turn holds collections till its
;;; frame is out) is counted, with when the first one came, into the row
;;; of the collection that follows.
;;;
;;; What a generation holds is read on the handler's thread, and Chez
;;; reads low on a thread that did not do all of the collection before:
;;; what another thread moved then (it ran that collection, or lent a hand
;;; while it waited) stays out of this thread's sight until its segments
;;; fill. So a "before" can be low by that much, some KB; what a
;;; generation grew or fell by is still right, unless this collection
;;; collects that very generation.
;;;
;;; The clock is a thread's reading too, and Chez keeps it level across a
;;; collection only for the thread that performs it: on another thread it
;;; steps by what the two hold in the segments they are filling, some KB
;;; either way. The profiler reads the clock on core1. A collection that
;;; core1 asks for runs in a span of the collector's own, which takes the
;;; step; one that another thread performs while a span of a window's is
;;; open leaves the step in that span's bytes, and its row says so
;;; (loose).

(library (schevana services allocation)
  (export allocation-clock allocation-held! allocation-collect!
          allocation-collections allocation-collection
          allocation-collection-count allocation-young
          allocation-request! allocation-record! allocation-recording?
          allocation-clear! allocation-paths allocation-places
          allocation-sampled allocation-report allocation-census!
          allocation-census allocation-census-mark! allocation-census-grown
          allocation-hours allocation-hours-count allocation-hours-slope
          allocation-count-library! allocation-counted-libraries
          allocation-libraries allocation-line-counts allocation-probe
          allocation-probe-draw)
  (import (chezscheme)
          (only (schevana base) at-load-once condition->string define-made
                define-state library-layer)
          (only (schevana core) *gpu-bytes-made* *procs* *windows* after
                collector-asking? collector-generation-bytes find-surface
                gpu-list-new notify now-ns pacer-ticks proc-id
                platform-process-bytes proc-name proc? record-list! reload!
                spawn surface-call surface-draw window-call
                window-content-size window-id window-title window?)
          (only (schevana reload) reload-count! reload-counted
                reload-source))

  (library-layer services)

  ;; Returns the bytes allocated so far, by every thread, collected or not:
  ;; a clock that only moves on. Reading it allocates nothing. Another
  ;; thread's bytes arrive a 16 KB segment at a time, as that thread takes
  ;; one.
  (define (allocation-clock) (+ (bytes-allocated) (bytes-deallocated)))

  ;; How many collections are kept, and the generations a row reads: 0 to
  ;; 4, the oldest that the tree's collector uses.
  (define allocation-kept 4096)
  (define allocation-generations 5)

  ;; A collection's numbers, by name: when it ended and how long it took
  ;; (ns, by now-ns's clock), the allocation clock then, the requests held
  ;; off before it and the ns since the first of them, the thread that ran
  ;; it, and whether it left its step in a span's bytes (1) or not (0).
  (define allocation-fields '(at pause clock held held-ns thread loose))

  ;; The log, made once: a ring of rows by seq (a collection's count since
  ;; boot, modulo the ring's size). Each field is an fxvector; before and
  ;; after hold a generation's bytes at row × generations + generation;
  ;; keys and parts hold the span that was open, as the profiler names it.
  (define-state *allocation-rows*
    (map (lambda (name) (cons name (make-fxvector allocation-kept 0)))
         allocation-fields))
  (define-state *allocation-before*
    (make-fxvector (* allocation-kept allocation-generations) 0))
  (define-state *allocation-after*
    (make-fxvector (* allocation-kept allocation-generations) 0))
  (define-state *allocation-keys* (make-vector allocation-kept #f))
  (define-state *allocation-parts* (make-vector allocation-kept #f))
  ;; how many collections were logged in all; the requests held off since
  ;; the last one, and when the first of them came (ns)
  (define-state *allocation-count* 0)
  (define-state *allocation-held* 0)
  (define-state *allocation-held-at* 0)

  (define (allocation-field name) (cdr (assq name *allocation-rows*)))

  ;; The fields' fxvectors, found once, since the handler writes them.
  (define-made allocation-at (allocation-field 'at))
  (define-made allocation-pause (allocation-field 'pause))
  (define-made allocation-clocks (allocation-field 'clock))
  (define-made allocation-helds (allocation-field 'held))
  (define-made allocation-held-ns (allocation-field 'held-ns))
  (define-made allocation-threads (allocation-field 'thread))
  (define-made allocation-looses (allocation-field 'loose))

  ;; Notes a request that the collector held off.
  (define (allocation-held!)
    (when (fx= *allocation-held* 0) (set! *allocation-held-at* (now-ns)))
    (set! *allocation-held* (fx+ *allocation-held* 1)))

  ;; Writes each generation's bytes into v, at row i, as the collector
  ;; reads them: a reading that would be under 0 (the bytes out of this
  ;; thread's sight are more than the generation holds) is 0.
  (define (allocation-read! v i)
    (do ([g 0 (fx+ g 1)]) ((fx= g allocation-generations))
      (fxvector-set! v (fx+ (fx* i allocation-generations) g)
                     (collector-generation-bytes g))))

  ;; Calls handler, the collect-request handler below this one, and logs
  ;; the collection it runs, with key and part, the span that was open
  ;; when it was asked for, and loose?, whether that span's bytes take the
  ;; clock's step. A call that collected nothing leaves no row.
  (define (allocation-collect! handler key part loose?)
    (let ([i (fxmodulo *allocation-count* allocation-kept)]
          [ran (collections)] [t0 (now-ns)])
      (allocation-read! *allocation-before* i)
      (handler)
      (unless (fx= (collections) ran)
        (let ([t1 (now-ns)])
          (allocation-read! *allocation-after* i)
          (fxvector-set! allocation-at i t1)
          (fxvector-set! allocation-pause i (fx- t1 t0))
          (fxvector-set! allocation-clocks i (allocation-clock))
          (fxvector-set! allocation-helds i *allocation-held*)
          (fxvector-set! allocation-held-ns i
                         (if (fx> *allocation-held* 0)
                             (fx- t0 *allocation-held-at*)
                             0))
          (fxvector-set! allocation-threads i
                         (if (threaded?) (get-thread-id) 0))
          (fxvector-set! allocation-looses i (if loose? 1 0))
          (vector-set! *allocation-keys* i key)
          (vector-set! *allocation-parts* i part)
          (set! *allocation-held* 0)
          (set! *allocation-count* (fx+ *allocation-count* 1))))))

  ;;; ---------------------------------------------------------------- readers
  ;;; What the log tells, as plain data. A collection is named by its seq,
  ;;; a fixnum that only grows; a seq is good while the ring keeps it.

  ;; Returns how many collections were logged in all: the seq that the
  ;; next one gets.
  (define (allocation-collection-count) *allocation-count*)

  ;; Returns the young generation as the collector has it, as two values,
  ;; which allocate nothing, for a view that reads them at every frame:
  ;; bytes, what was allocated since the last collection logged, and limit,
  ;; the growth at which Chez asks the collector for the next one, or #f
  ;; while a request is held off.
  (define (allocation-young)
    (let* ([n *allocation-count*]
           [since (if (> n 0)
                      (fxvector-ref allocation-clocks
                                    (modulo (- n 1) allocation-kept))
                      0)]
           [trip (if (and *allocation-recording?*
                          (fx>= *allocation-collected-at* 0))
                     *allocation-trip*
                     (collect-trip-bytes))])
      (values (max 0 (- (allocation-clock) since))
              (and (< trip (expt 2 40)) trip))))

  ;; Returns the seqs of the collections kept, the newest first.
  (define (allocation-collections)
    (let ([n *allocation-count*])
      (let loop ([seq (max 0 (- n allocation-kept))] [acc '()])
        (if (= seq n) acc (loop (+ seq 1) (cons seq acc))))))

  (define (allocation-kept? seq)
    (and (fixnum? seq) (< -1 seq *allocation-count*)
         (>= seq (max 0 (- *allocation-count* allocation-kept)))))

  ;; A generation's bytes in row i of v, for each generation.
  (define (allocation-generations-of v i)
    (map (lambda (g) (fxvector-ref v (+ (* i allocation-generations) g)))
         (iota allocation-generations)))

  ;; Which of the collector's passes a collection was, told from what the
  ;; generations held: settle, when generation 4 changed (all into 4: no
  ;; other pass touches it); old, when generation 2 or 3 fell (the pass
  ;; that collects 3 into itself); middle, when generation 1 fell (the pass
  ;; from 1 into 2); else young. A pass that found the generations it
  ;; collects already empty reads as the pass below it.
  (define (allocation-pass before after)
    (let ([fell? (lambda (g) (< (list-ref after g) (list-ref before g)))])
      (cond [(not (= (list-ref after 4) (list-ref before 4))) 'settle]
            [(or (fell? 2) (fell? 3)) 'old]
            [(fell? 1) 'middle]
            [else 'young])))

  ;; Returns all that is known of collection seq (the last one, when none
  ;; is named), as an association list, or #f when there is none or the
  ;; ring has let it go: its seq; its pass (allocation-pass);
  ;; when it ended and its pause (ns); the bytes allocated since the
  ;; collection before it (#f for the oldest kept), and the bytes that
  ;; survived it, which are what the generations above 0 grew by; each
  ;; generation's bytes before and after; the requests held off before it,
  ;; and for how long (ns); the thread that ran it; the span that was open
  ;; when it was asked for, (key . part), as the profiler has it ((gc . #f)
  ;; when the collector itself asked); and whether it is loose: another
  ;; thread ran it while that span, not the collector's, was open, so the
  ;; span's bytes are off by some KB either way.
  (define allocation-collection
    (case-lambda
      [() (allocation-collection (- *allocation-count* 1))]
      [(seq) (allocation-collection-of seq)]))

  (define (allocation-collection-of seq)
    (and (allocation-kept? seq)
         (let* ([i (modulo seq allocation-kept)]
                [before (allocation-generations-of *allocation-before* i)]
                [after (allocation-generations-of *allocation-after* i)]
                [ref (lambda (name) (fxvector-ref (allocation-field name) i))])
           `((seq . ,seq)
             (pass . ,(allocation-pass before after))
             (at . ,(ref 'at))
             (pause . ,(ref 'pause))
             (allocated
              . ,(and (allocation-kept? (- seq 1))
                      (- (ref 'clock)
                         (fxvector-ref (allocation-field 'clock)
                                       (modulo (- seq 1) allocation-kept)))))
             (survived
              . ,(apply + (map (lambda (b a) (max 0 (- a b)))
                               (cdr before) (cdr after))))
             (before . ,before)
             (after . ,after)
             (held . ,(ref 'held))
             (held-ns . ,(ref 'held-ns))
             (thread . ,(ref 'thread))
             (span . ,(cons (vector-ref *allocation-keys* i)
                            (vector-ref *allocation-parts* i)))
             (loose . ,(= (ref 'loose) 1))))))

  ;;; ---------------------------------------------------------------- the tap
  ;;; Which procedures allocate: samples of core1's stack, taken a random
  ;;; number of bytes apart while a recording is on.
  ;;;
  ;;; The alarm is Chez's own request for a collection. Chez asks when the
  ;;; young generation has grown by the trip (collect-trip-bytes) since the
  ;;; last collection; while recording, the trip is set a stride ahead of
  ;;; that growth after each request, so Chez asks at the bytes chosen
  ;;; here. A request reaches the collector only when the collector asked
  ;;; for it itself, or when the growth has come to the trip that the
  ;;; collector left, so collections come when they would. The growth is
  ;;; what the clock has moved since the last collection, not a count of
  ;;; the strides asked for: a thread may notice a request long after the
  ;;; bytes that brought it (Chez 10.0.0, when its C code allocates).
  ;;;
  ;;; A sample is the stack as the handler finds it, read in place, weighed
  ;;; by what the clock moved since the request before, and tallied into a
  ;;; tree of call paths under the span that was open. The stack is seen at
  ;;; the thread's first trap after the allocation that passed the trip, so
  ;;; the callers are right and the innermost frame may be a neighbor's.
  ;;; When Chez has another thread run the handler, core1's stack is out of
  ;;; sight, and the bytes stay with the span.

  ;; The most frames of a sample's path that are kept, the innermost ones;
  ;; the most nodes the tree grows to; and the most samples a second: past
  ;; it the stride doubles, and it halves again, down to the stride asked
  ;; for, once samples come four times slower.
  (define allocation-depth-most 128)
  (define allocation-nodes-most 262144)
  (define allocation-samples-most 500)
  ;; The least stride: Chez looks at the trip as a thread takes a segment.
  (define allocation-segment 16384)

  (define-state *allocation-recording?* #f)
  ;; the mean bytes between samples, as asked for and as it is now
  (define-state *allocation-stride* 65536)
  (define-state *allocation-stride-now* 65536)
  ;; the clock at the last collection, which the young generation's growth
  ;; is counted from, or -1 while the tap waits for a collection to count
  ;; from; and the trip that the collector left
  (define-state *allocation-collected-at* -1)
  (define-state *allocation-trip* 0)
  ;; the collections so far and the clock, as a request last left them
  (define-state *allocation-seen* 0)
  (define-state *allocation-sampled-at* 0)
  ;; the samples, the bytes they stand for, and the bytes no sample saw
  (define-state *allocation-samples* 0)
  (define-state *allocation-sampled* 0)
  (define-state *allocation-unseen* 0)
  ;; the random strides' seed; the second samples are counted in (by
  ;; now-ns) and its samples
  (define-state *allocation-seed* 12345)
  (define-state *allocation-second* 0)
  (define-state *allocation-second-samples* 0)
  ;; a sample on its way to the walk: its span's node and its bytes
  (define-state *allocation-node* #f)
  (define-state *allocation-weight* 0)

  ;; The tree of call paths. Node 0 is the root, its children are spans
  ;; (key . part), and under a span lie the procedures (code objects) from
  ;; the outermost caller in. A node's key is in *allocation-node-keys*,
  ;; and its numbers at 5 × node in *allocation-nodes*: its parent, its
  ;; first child and its next sibling (0 for none), the bytes of the
  ;; samples that end at it, and how many they are.
  (define-state *allocation-node-keys* (make-vector 1024 #f))
  (define-state *allocation-nodes* (make-fxvector (* 5 1024) 0))
  (define-state *allocation-node-count* 1)
  ;; a sample's frames, the innermost first
  (define-made allocation-frames (make-vector allocation-depth-most #f))

  (define (allocation-node-ref node field)
    (fxvector-ref *allocation-nodes* (fx+ (fx* node 5) field)))

  (define (allocation-node-set! node field n)
    (fxvector-set! *allocation-nodes* (fx+ (fx* node 5) field) n))

  ;; Adds a node with key under parent and returns it, or #f when the tree
  ;; is as large as it gets. The vectors double as they fill.
  (define (allocation-node-add! parent key)
    (let ([i *allocation-node-count*])
      (and (fx< i allocation-nodes-most)
           (begin
             (when (fx= i (vector-length *allocation-node-keys*))
               (let ([keys (make-vector (fx* 2 i) #f)]
                     [nodes (make-fxvector (fx* 10 i) 0)])
                 (do ([j 0 (fx+ j 1)]) ((fx= j i))
                   (vector-set! keys j (vector-ref *allocation-node-keys* j)))
                 (do ([j 0 (fx+ j 1)]) ((fx= j (fx* 5 i)))
                   (fxvector-set! nodes j (fxvector-ref *allocation-nodes* j)))
                 (set! *allocation-node-keys* keys)
                 (set! *allocation-nodes* nodes)))
             (vector-set! *allocation-node-keys* i key)
             (allocation-node-set! i 0 parent)
             (allocation-node-set! i 2 (allocation-node-ref parent 1))
             (allocation-node-set! parent 1 i)
             (set! *allocation-node-count* (fx+ i 1))
             i))))

  ;; Returns node's child whose key is key (a code object, or a symbol),
  ;; added when there is none.
  (define (allocation-child! node key)
    (let find ([c (allocation-node-ref node 1)])
      (cond [(fx= c 0) (allocation-node-add! node key)]
            [(eq? (vector-ref *allocation-node-keys* c) key) c]
            [else (find (allocation-node-ref c 2))])))

  ;; Returns the root's child for the span key and part, added when there
  ;; is none.
  (define (allocation-span-node! key part)
    (let find ([c (allocation-node-ref 0 1)])
      (cond [(fx= c 0) (allocation-node-add! 0 (cons key part))]
            [(let ([span (vector-ref *allocation-node-keys* c)])
               (and (eqv? (car span) key) (eq? (cdr span) part)))
             c]
            [else (find (allocation-node-ref c 2))])))

  ;; Tallies the sample on its way: its n frames in allocation-frames,
  ;; under its span's node, the outermost first; deeper? when the stack
  ;; went on below them, and they hang under a node of that name. With no
  ;; node to be had the bytes are unseen.
  (define (allocation-tally! n deeper?)
    (let down ([node (if (and deeper? *allocation-node*)
                         (allocation-child! *allocation-node* 'deeper)
                         *allocation-node*)]
               [i (fx- n 1)])
      (cond
        [(not node)
         (set! *allocation-unseen*
           (fx+ *allocation-unseen* *allocation-weight*))]
        [(fx< i 0)
         (allocation-node-set! node 3 (fx+ (allocation-node-ref node 3)
                                           *allocation-weight*))
         (allocation-node-set! node 4 (fx+ (allocation-node-ref node 4) 1))
         (set! *allocation-samples* (fx+ *allocation-samples* 1))
         (set! *allocation-sampled* (fx+ *allocation-sampled*
                                         *allocation-weight*))]
        [else
         (down (allocation-child! node (vector-ref allocation-frames i))
               (fx- i 1))])))

  ;; Calls one of the procedures that Chez keeps for itself, by its name
  ;; there (a library's source is read as R6RS, which has no #% for them).
  (define-syntax allocation-chez
    (syntax-rules ()
      [(_ name argument ...) (($primitive name) argument ...)]))

  ;; The names of the frames that lie between the handler's continuation
  ;; and the code that a request interrupted: the profiler's handler and
  ;; the tap's own, and Chez's way into a handler (docs/CHEZ.md).
  (define allocation-way-in
    '("allocation-sample!" "allocation-request!" "profile-collect"
      "dynamic-wind" "enable-interrupts"))

  ;; Takes the handler's continuation k and tallies the sample on its way.
  ;; The frames are read where they lie, with Chez's own readers of a
  ;; continuation's stack (docs/CHEZ.md): nothing is split off or copied,
  ;; and nothing allocated.
  (define (allocation-walk! k)
    (let loop ([k k] [at #f] [n 0] [in? #t])
      (cond
        [(or (not (allocation-chez $continuation? k))
             (eq? k ($primitive $null-continuation)))
         (allocation-tally! n #f)]
        [(fx= n allocation-depth-most) (allocation-tally! n #t)]
        [else
         (let* ([code
                 (if at
                     (allocation-chez $continuation-stack-return-code k at)
                     (allocation-chez $continuation-return-code k))]
                [below
                 (if at
                     (fx- at
                          (allocation-chez
                           $continuation-stack-return-frame-words k at))
                     (fx- (allocation-chez $continuation-stack-clength k)
                          (allocation-chez
                           $continuation-return-frame-words k)))]
                [in? (and in?
                          (member (allocation-chez $code-name code)
                                  allocation-way-in)
                          #t)]
                [n (if in?
                       n
                       (begin (vector-set! allocation-frames n code)
                              (fx+ n 1)))])
           (if (fx> below 0)
               (loop k below n in?)
               (loop (allocation-chez $continuation-link k) #f n in?)))])))

  ;; Takes a sample of weight bytes for the span key and part: with here?,
  ;; this thread's stack is core1's and is walked; else the bytes stay with
  ;; the span.
  (define (allocation-sample! key part here? weight)
    (set! *allocation-node* (allocation-span-node! key part))
    (set! *allocation-weight* weight)
    (if here?
        (call/cc allocation-walk!)
        (allocation-tally! 0 #f)))

  ;; Counts a sample in its second, and at a second's turn sets the stride
  ;; by how many the last one had.
  (define (allocation-pace!)
    (let ([second (fxquotient (now-ns) 1000000000)])
      (if (fx= second *allocation-second*)
          (set! *allocation-second-samples*
            (fx+ *allocation-second-samples* 1))
          (begin
            (cond
              [(fx> *allocation-second-samples* allocation-samples-most)
               (set! *allocation-stride-now* (fx* 2 *allocation-stride-now*))]
              [(and (fx< (fx* 4 *allocation-second-samples*)
                         allocation-samples-most)
                    (fx> *allocation-stride-now* *allocation-stride*))
               (set! *allocation-stride-now*
                 (fxquotient *allocation-stride-now* 2))])
            (set! *allocation-second* second)
            (set! *allocation-second-samples* 1)))))

  ;; Returns the bytes to the next alarm: from half the stride to one and a
  ;; half, at random, so that no loop keeps step with the samples.
  (define (allocation-next-stride)
    (set! *allocation-seed*
      (fxlogand (fx+ (fx* *allocation-seed* 1103515) 12345) #x7fffffff))
    (fx+ (fxquotient *allocation-stride-now* 2)
         (fxmodulo (fxsrl *allocation-seed* 8) *allocation-stride-now*)))

  ;; Ends a request: sets the next alarm, a stride on from the young
  ;; generation's growth, which starts over when the request collected?.
  ;; An alarm short of the collector's trip never jumps past it. With
  ;; nothing to count from (not armed?, and no collection now), the
  ;; collector's trip stands.
  (define (allocation-alarm-next! collected? armed?)
    (let ([now (allocation-clock)])
      (set! *allocation-seen* (collections))
      (cond [collected? (set! *allocation-collected-at* now)]
            [(not armed?) (set! *allocation-collected-at* -1)])
      (if (fx< *allocation-collected-at* 0)
          (collect-trip-bytes *allocation-trip*)
          (let* ([growth (fxmax 0 (fx- now *allocation-collected-at*))]
                 [next (fx+ growth (allocation-next-stride))])
            (collect-trip-bytes
             (if (and (fx< growth *allocation-trip*)
                      (fx> next *allocation-trip*))
                 *allocation-trip*
                 next))))
      (set! *allocation-sampled-at* now)))

  ;; The profiler's collect-request handler comes here with each request:
  ;; the span that was open (key and part), whether this thread is core1
  ;; (here?), and proceed, which it calls with those three to pass the
  ;; request on to the collector. Off, every request is passed on. On, a
  ;; request that the collector did not ask for is the tap's alarm: a
  ;; sample, passed on only when the young generation has grown to the
  ;; trip that the collector left. Bytes from before the tap had a
  ;; collection to count from, or up to a collection that the collector
  ;; asked for, are no sample's: unseen.
  (define (allocation-request! proceed key part here?)
    (if (not *allocation-recording?*)
        (proceed key part here?)
        (let* ([ran (collections)]
               [now (allocation-clock)]
               ;; a collection that the tap did not see pass leaves it
               ;; with nothing to count from
               [armed? (and (fx>= *allocation-collected-at* 0)
                            (fx= ran *allocation-seen*))]
               [alarm? (and armed? (not (collector-asking?)))]
               [weight (fxmax 0 (fx- now *allocation-sampled-at*))])
          (if alarm?
              (begin
                (allocation-pace!)
                (allocation-sample! key part here? weight))
              (set! *allocation-unseen* (fx+ *allocation-unseen* weight)))
          (when (or (not alarm?)
                    (fx>= (fx- now *allocation-collected-at*)
                          *allocation-trip*))
            (proceed key part here?)
            (set! *allocation-trip* (collect-trip-bytes)))
          (allocation-alarm-next! (not (fx= (collections) ran)) armed?))))

  ;; (allocation-record! #t) starts a recording, with a sample every 64 KB
  ;; or so; (allocation-record! #t (* 16 1024)) with one every 16 KB, the
  ;; least; (allocation-record! #f) stops it, and gives the trip back to
  ;; the collector. The samples add up until (allocation-clear!). The tap
  ;; rides the profiler's handler, so it records only while the profiler
  ;; is on. A recording starts by asking for a collection, to count the
  ;; young generation's growth from; when a frame turn holds that off, it
  ;; starts with the collection at the turn's end.
  (define allocation-record!
    (case-lambda
      [(on?) (allocation-record! on? *allocation-stride*)]
      [(on? stride)
       (with-interrupts-disabled
         (when (and *allocation-recording?*
                    (fx>= *allocation-collected-at* 0))
           (collect-trip-bytes *allocation-trip*))
         (set! *allocation-recording?* (and on? #t))
         (set! *allocation-stride* (max allocation-segment stride))
         (set! *allocation-stride-now* *allocation-stride*)
         (set! *allocation-collected-at* -1)
         (set! *allocation-trip* (collect-trip-bytes))
         (set! *allocation-seen* (collections))
         (set! *allocation-sampled-at* (allocation-clock)))
       (when on? (collect-rendezvous))]))

  (define (allocation-recording?) *allocation-recording?*)

  ;; Forgets every sample.
  (define (allocation-clear!)
    (with-interrupts-disabled
      (set! *allocation-node-keys* (make-vector 1024 #f))
      (set! *allocation-nodes* (make-fxvector (* 5 1024) 0))
      (set! *allocation-node-count* 1)
      (vector-fill! allocation-frames #f)
      (set! *allocation-node* #f)
      (set! *allocation-samples* 0)
      (set! *allocation-sampled* 0)
      (set! *allocation-unseen* 0)
      (set! *allocation-sampled-at* (allocation-clock))))

  ;;; ---------------------------------------------------------------- the
  ;;; tap's readers. They run on core1 between requests; one that a request
  ;;; interrupts may miss the sample it brings.

  ;; What the inspector says of a code object, kept by the code object: a
  ;; reload's old code goes, and its entry with it.
  (define-state *allocation-places* (make-weak-eq-hashtable))

  ;; Returns (name file line) for a code object, each #f when unknown: the
  ;; procedure's name, and where its source begins.
  (define (allocation-place code)
    (or (eq-hashtable-ref *allocation-places* code #f)
        (let* ([name (allocation-chez $code-name code)]
               [place (call-with-values
                        (lambda () ((inspect/object code) 'source-path))
                        (case-lambda
                          [(path line char) (list name path line)]
                          [(path . position) (list name path #f)]
                          [() (list name #f #f)]))])
          (eq-hashtable-set! *allocation-places* code place)
          place)))

  ;; Returns whether a node's key is a code object.
  (define (allocation-code? key)
    (and key (not (pair? key)) (not (symbol? key))))

  ;; Returns a node's children.
  (define (allocation-children node)
    (let each ([c (allocation-node-ref node 1)] [acc '()])
      (if (fx= c 0) acc (each (allocation-node-ref c 2) (cons c acc)))))

  ;; Returns the tree of call paths as plain data. A node is (what self
  ;; total samples child ...): what it is, the bytes of the samples that
  ;; end at it, those bytes with its children's, the samples that end at
  ;; it, and its children, the heaviest first. The root is #f, its children
  ;; are spans, (span key . part), and under them a procedure is (name file
  ;; line); deeper stands for the callers of a path too deep to keep.
  (define (allocation-paths)
    (let node ([i 0])
      (let* ([key (vector-ref *allocation-node-keys* i)]
             [children (sort (lambda (a b) (> (caddr a) (caddr b)))
                             (map node (allocation-children i)))]
             [self (allocation-node-ref i 3)])
        (cons* (cond [(pair? key) (cons 'span key)]
                     [(allocation-code? key) (allocation-place key)]
                     [else key])
               self
               (apply + self (map caddr children))
               (allocation-node-ref i 4)
               children))))

  ;; Returns the procedures sampled, as association lists: name, file and
  ;; line; self, the bytes of the samples whose innermost frame it is; own,
  ;; those of the samples where it is the innermost frame with a source
  ;; (the place in a program's own code that a sample comes down to, when
  ;; the innermost frames are Chez's); total, those of the samples it is
  ;; anywhere in; and samples, how many have it innermost. The heaviest by
  ;; own come first, then by self.
  (define (allocation-places)
    (let ([rows (make-eq-hashtable)])
      (define (add! code field n)
        (let ([row (or (eq-hashtable-ref rows code #f)
                       (let ([row (make-vector 4 0)])
                         (eq-hashtable-set! rows code row)
                         row))])
          (vector-set! row field (+ (vector-ref row field) n))))
      ;; path holds the code objects from here out, and once those among
      ;; them that differ
      (let walk ([i 0] [path '()] [once '()])
        (let* ([key (vector-ref *allocation-node-keys* i)]
               [code? (allocation-code? key)]
               [path (if code? (cons key path) path)]
               [once (if (and code? (not (memq key once)))
                         (cons key once)
                         once)]
               [self (allocation-node-ref i 3)])
          (when (and code? (> self 0))
            (add! key 0 self)
            (add! key 3 (allocation-node-ref i 4))
            (let own ([path path])
              (cond [(null? path) (void)]
                    [(cadr (allocation-place (car path)))
                     (add! (car path) 1 self)]
                    [else (own (cdr path))]))
            (for-each (lambda (code) (add! code 2 self)) once))
          (for-each (lambda (c) (walk c path once))
                    (allocation-children i))))
      (let-values ([(codes counts) (hashtable-entries rows)])
        (map (lambda (entry)
               (let ([place (allocation-place (car entry))]
                     [n (cdr entry)])
                 `((name . ,(car place))
                   (file . ,(cadr place))
                   (line . ,(caddr place))
                   (self . ,(vector-ref n 0))
                   (own . ,(vector-ref n 1))
                   (total . ,(vector-ref n 2))
                   (samples . ,(vector-ref n 3)))))
             (sort (lambda (a b)
                     (let ([a (cdr a)] [b (cdr b)])
                       (or (> (vector-ref a 1) (vector-ref b 1))
                           (and (= (vector-ref a 1) (vector-ref b 1))
                                (> (vector-ref a 0) (vector-ref b 0))))))
                   (map cons (vector->list codes) (vector->list counts)))))))

  ;; Returns the recording's numbers: whether it is on, the stride asked
  ;; for and the stride now, the samples, the bytes they stand for, the
  ;; bytes no sample saw, and the tree's nodes.
  (define (allocation-sampled)
    `((recording . ,*allocation-recording?*)
      (stride . ,*allocation-stride*)
      (stride-now . ,*allocation-stride-now*)
      (samples . ,*allocation-samples*)
      (bytes . ,*allocation-sampled*)
      (unseen . ,*allocation-unseen*)
      (nodes . ,(- *allocation-node-count* 1))))

  ;; (allocation-report) prints the 20 procedures that allocate most, by
  ;; own, or (allocation-report 50) the first 50: each one's share of the
  ;; bytes sampled, its KB, its name, and its file and line.
  (define allocation-report
    (case-lambda
      [() (allocation-report 20)]
      [(most)
       (let ([rows (allocation-places)] [all (max 1 *allocation-sampled*)])
         (printf "~a samples of ~a KB; ~a KB unseen\n" *allocation-samples*
                 (quotient *allocation-sampled* 1024)
                 (quotient *allocation-unseen* 1024))
         (for-each
          (lambda (row)
            (let ([ref (lambda (name) (cdr (assq name row)))])
              (printf "~5,1f%  ~8d KB  ~a  ~a\n"
                      (/ (* 100.0 (ref 'own)) all)
                      (quotient (ref 'own) 1024)
                      (or (ref 'name) "(no name)")
                      (cond [(not (ref 'file)) ""]
                            [(ref 'line)
                             (format "~a:~a" (path-last (ref 'file))
                                     (ref 'line))]
                            [else (path-last (ref 'file))]))))
          (list-head rows (min most (length rows)))))]))

  ;;; ---------------------------------------------------------------- the
  ;;; census: the live heap on demand, by kind and by owner. It takes one
  ;;; full collection with Chez's counts of objects by type on, and then
  ;;; charges each owner what it alone reaches (compute-size-increments,
  ;;; in Chez's guide): first the symbols, which hold the code and the
  ;;; names; then each library's states, from the layers below to the
  ;;; apps; then each window and each process. Nothing reached through a
  ;;; later owner is charged to an earlier one, so a window is charged what
  ;;; it reaches through its own record, and a state what is reached only
  ;;; through it. Chez counts only while every other thread waits, so both
  ;;; run in the collect-request handler, at a rendezvous that the census
  ;;; asks for.

  ;; The tree's folders and their layers, a state's file says whose it is;
  ;; the layers in the order their states are charged, the shared first.
  (define allocation-census-folders
    '(("schevana/core0/" . "core0")
      ("schevana/recorder/" . "recorder")
      ("schevana/core/" . "core")
      ("schevana/kits/" . "kits")
      ("schevana/services/" . "services")
      ("schevana/styles/" . "looks")
      ("schevana/palettes/" . "looks")
      ("schevana/wallpapers/" . "looks")
      ("schevana/desktop/" . "desktop")
      ("schevana/apps/" . "apps")
      ("demo/" . "demos")
      ("games/" . "games")
      ("schevana/" . "foundation")))
  (define allocation-census-layers
    '("foundation" "core0" "recorder" "core" "kits" "services" "looks"
      "desktop" "apps" "demos" "games" "files"))

  ;; Returns where the last copy of part is in text, or #f.
  (define (allocation-census-last text part)
    (let ([n (string-length part)])
      (let loop ([at (- (string-length text) n)])
        (cond [(< at 0) #f]
              [(string=? (substring text at (+ at n)) part) at]
              [else (loop (- at 1))]))))

  ;; Returns a state's file as (place . layer): its place in the tree,
  ;; "schevana/core/windows.sls", and its layer. A file outside the tree is
  ;; its own place, in the layer "files".
  (define (allocation-census-place path)
    (let loop ([folders allocation-census-folders])
      (if (null? folders)
          (cons path "files")
          (let* ([folder (caar folders)]
                 [at (allocation-census-last path
                                             (string-append "/" folder))]
                 [place (and at (substring path (+ at 1)
                                           (string-length path)))])
            (if (and place
                     ;; a foundation's file sits in the folder itself
                     (or (not (string=? (cdar folders) "foundation"))
                         (not (allocation-census-last
                               (substring place (string-length folder)
                                          (string-length place))
                               "/"))))
                (cons place (cdar folders))
                (loop (cdr folders)))))))

  ;; Returns the states of the tree's libraries as ((place layer name
  ;; value) ...), the shared layers first. A state is kept under a symbol
  ;; whose name is "schevana-state", its file and its own name ((schevana
  ;; base)); its value is read there (docs/CHEZ.md). One whose value is a
  ;; window or a process, or that holds nothing, is left out: a window is
  ;; charged as itself.
  (define (allocation-census-states)
    (let ([prefix "schevana-state "])
      (define (state symbol)
        (let* ([name (gensym->unique-string symbol)]
               [space (allocation-census-last name " ")]
               [file (allocation-census-place
                      (substring name (string-length prefix) space))]
               [value (allocation-chez $top-level-value symbol)])
          (and (not (or (window? value) (proc? value) (fixnum? value)
                        (boolean? value) (null? value) (char? value)))
               (list (car file) (cdr file)
                     (substring name (+ space 1) (string-length name))
                     value))))
      (let ([states
             (filter (lambda (x) x)
                     (map state
                          (filter
                           (lambda (s)
                             (and (gensym? s)
                                  (let ([name (gensym->unique-string s)])
                                    (and (> (string-length name)
                                            (string-length prefix))
                                         (string=? (substring
                                                    name 0
                                                    (string-length prefix))
                                                   prefix)))
                                  (allocation-chez $top-level-bound? s)))
                           (oblist))))]
            [rank (lambda (layer)
                    (length (member layer
                                    (reverse allocation-census-layers))))])
        (sort (lambda (a b)
                (or (< (rank (cadr a)) (rank (cadr b)))
                    (and (= (rank (cadr a)) (rank (cadr b)))
                         (string<? (car a) (car b)))))
              states))))

  ;; The census asked for: its roots until the handler takes it, then what
  ;; the handler found; the last census; and the mark.
  (define-state *allocation-census-roots* #f)
  (define-state *allocation-census-found* #f)
  (define-state *allocation-census* #f)
  (define-state *allocation-census-mark* #f)

  ;; The collect-request handler while a census is asked for: the first
  ;; request takes it, as a collection of the log's, and the others go to
  ;; plain, the handler below. What it finds is (kinds sizes live pause
  ;; charge), on the thread that collected, which reads the generations
  ;; right.
  (define (allocation-census-collect! plain)
    (let ([roots *allocation-census-roots*] [g (collect-maximum-generation)])
      (if (not roots)
          (plain)
          (let ([kinds '()] [pause 0])
            (set! *allocation-census-roots* #f)
            (allocation-collect!
             (lambda ()
               (let ([t0 (now-ns)])
                 (enable-object-counts #t)
                 (collect g g g)
                 (enable-object-counts #f)
                 (set! pause (fx- (now-ns) t0))
                 (set! kinds (object-counts))))
             'census #f #f)
            (let* ([live (apply + (map collector-generation-bytes
                                       (iota (+ g 1))))]
                   [t0 (now-ns)]
                   [sizes (compute-size-increments roots)])
              (set! *allocation-census-found*
                (list kinds sizes live pause (fx- (now-ns) t0))))))))

  ;; Returns a node of the census's tree of owners, (label bytes child
  ;; ...), its children the heaviest first.
  (define (allocation-census-node label bytes children)
    (cons* label bytes (sort (lambda (a b) (> (cadr a) (cadr b))) children)))

  ;; Returns the nodes for the states, a layer each, each file under its
  ;; layer and each state under its file.
  (define (allocation-census-layer-nodes states sizes)
    (define (group key items)
      (let loop ([items items] [groups '()])
        (if (null? items)
            (reverse groups)
            (let* ([k (key (car items))]
                   [same (assoc k groups)])
              (if same
                  (begin (set-cdr! same (append (cdr same) (list (car items))))
                         (loop (cdr items) groups))
                  (loop (cdr items) (cons (list k (car items)) groups)))))))
    (define (sum nodes) (apply + (map cadr nodes)))
    (map (lambda (layer)
           (let ([files
                  (map (lambda (file)
                         (let ([leaves (map (lambda (s)
                                              (list (caddr (car s)) (cdr s)))
                                            (cdr file))])
                           (allocation-census-node
                            (let ([place (car file)])
                              (if (and (> (string-length place) 9)
                                       (string=? (substring place 0 9)
                                                 "schevana/"))
                                  (substring place 9 (string-length place))
                                  place))
                            (sum leaves) leaves)))
                       (group caar (cdr layer)))])
             (allocation-census-node (car layer) (sum files) files)))
         (group cadar (map cons states sizes))))

  ;; Returns the census that the handler found, as (allocation-census)
  ;; gives it.
  (define (allocation-census-make states windows procs found)
    (let* ([kinds (car found)] [sizes (cadr found)] [live (caddr found)]
           [names (car sizes)]
           [state-sizes (list-head (cdr sizes) (length states))]
           [others (list-tail (cdr sizes) (length states))]
           [owned (lambda (label things sizes name-of)
                    (let ([leaves (map (lambda (x n) (list (name-of x) n))
                                       things sizes)])
                      (allocation-census-node label (apply + sizes) leaves)))]
           [children
            (append
             (list (list "code and names" names))
             (allocation-census-layer-nodes states state-sizes)
             (list (owned "windows" windows
                          (list-head others (length windows))
                          (lambda (w)
                            (format "~a (~a)" (window-title w)
                                    (window-id w))))
                   (owned "processes" procs
                          (list-tail others (length windows))
                          (lambda (p)
                            (format "~a (~a)" (proc-name p) (proc-id p))))))]
           [charged (apply + (map cadr children))])
      `((at . ,(now-ns))
        (pause . ,(cadddr found))
        (charge . ,(car (cddddr found)))
        (bytes . ,live)
        (kinds . ,(allocation-census-kinds kinds))
        (owners . ,(allocation-census-node
                    "heap" (max live charged)
                    (cons (list "the rest" (max 0 (- live charged)))
                          children))))))

  ;; Returns Chez's counts as ((name count bytes) ...), the heaviest first:
  ;; a type's name, or a record type's, over the generations that are
  ;; collected (the static one, Chez's own, left out).
  (define (allocation-census-kinds counts)
    (let ([table (make-eq-hashtable)])
      (for-each
       (lambda (entry)
         (let ([name (let ([t (car entry)])
                       (if (record-type-descriptor? t)
                           (record-type-name t)
                           t))])
           (for-each
            (lambda (g)
              (unless (eq? (car g) 'static)
                (hashtable-update! table name
                                   (lambda (old)
                                     (cons (+ (car old) (cadr g))
                                           (+ (cdr old) (cddr g))))
                                   '(0 . 0))))
            (cdr entry))))
       counts)
      (let-values ([(names sums) (hashtable-entries table)])
        (sort (lambda (a b) (> (caddr a) (caddr b)))
              (map (lambda (name sum) (list name (car sum) (cdr sum)))
                   (vector->list names) (vector->list sums))))))

  ;; (allocation-census!) takes a census now and returns it. It is a full
  ;; collection, so the world stops for it (some 40 ms for 100 MB here, and
  ;; as long again to charge the owners); the log has it, asked by census.
  (define (allocation-census!)
    (let* ([states (allocation-census-states)]
           [windows *windows*] [procs *procs*]
           [plain (collect-request-handler)])
      (set! *allocation-census-found* #f)
      (set! *allocation-census-roots*
        (append (list (oblist)) (map cadddr states) windows procs))
      (dynamic-wind
        (lambda ()
          (collect-request-handler
           (lambda () (allocation-census-collect! plain))))
        (lambda () (collect-rendezvous))
        (lambda ()
          (set! *allocation-census-roots* #f)
          (collect-request-handler plain)))
      (let ([found *allocation-census-found*])
        (set! *allocation-census-found* #f)
        (when found
          (set! *allocation-census*
            (allocation-census-make states windows procs found)))
        *allocation-census*)))

  ;; Returns the last census, or #f: an association list of at, when it
  ;; was taken (ns); pause, its collection's; charge, the ns it took to
  ;; charge the owners; bytes, the heap it found; kinds, ((name count
  ;; bytes) ...); and owners, a tree whose nodes are (label bytes child
  ;; ...): the heap, then the code and names, each layer with its files and
  ;; their states, the windows, the processes, and the rest, which no owner
  ;; reaches (Chez's own, and the census's lists).
  (define (allocation-census) *allocation-census*)

  ;; Keeps the last census as the mark, which (allocation-census-grown)
  ;; compares the next one with.
  (define (allocation-census-mark!)
    (set! *allocation-census-mark* *allocation-census*))

  ;; Returns what changed from the mark to the last census, or #f with
  ;; none: an association list of at and bytes, the mark's; kinds, ((name .
  ;; bytes) ...); and owners, ((path . bytes) ...), a path being the labels
  ;; from the heap down, ("services" "services/allocation.sls"
  ;; "*allocation-census*"). Each lists what grew or shrank, the most grown
  ;; first.
  (define (allocation-census-grown)
    (let ([mark *allocation-census-mark*] [now *allocation-census*])
      (define (ref c name) (cdr (assq name c)))
      (define (paths node)
        (let walk ([node node] [path '()])
          (let ([path (append path (list (car node)))])
            (cons (cons path (cadr node))
                  (apply append
                         (map (lambda (c) (walk c path)) (cddr node)))))))
      (define (changes old new)
        (sort (lambda (a b) (> (cdr a) (cdr b)))
              (filter (lambda (x) (not (= (cdr x) 0)))
                      (append
                       (map (lambda (x)
                              (let ([was (assoc (car x) old)])
                                (cons (car x)
                                      (- (cdr x) (if was (cdr was) 0)))))
                            new)
                       (map (lambda (x) (cons (car x) (- (cdr x))))
                            (filter (lambda (x) (not (assoc (car x) new)))
                                    old))))))
      (and mark now (not (eq? mark now))
           `((at . ,(ref mark 'at))
             (bytes . ,(ref mark 'bytes))
             (kinds . ,(changes
                        (map (lambda (k) (cons (car k) (caddr k)))
                             (ref mark 'kinds))
                        (map (lambda (k) (cons (car k) (caddr k)))
                             (ref now 'kinds))))
             (owners . ,(changes (paths (ref mark 'owners))
                                 (paths (ref now 'owners))))))))

  ;;; ---------------------------------------------------------------- the
  ;;; hours: a row a minute for two days of what the heap holds, so that a
  ;;; generation that grows while no pass collects it shows as a slope.

  (define allocation-hours-kept 2880)
  (define allocation-hours-fields
    '(at 0 1 2 3 4 memory process gpu collections pause))
  (define allocation-hours-width 11)
  (define-state *allocation-hours*
    (make-fxvector (* allocation-hours-kept allocation-hours-width) 0))
  (define-state *allocation-hours-count* 0)

  ;; Returns the longest pause of the collections logged since ns.
  (define (allocation-longest-since ns)
    (let loop ([seq (fx- *allocation-count* 1)] [most 0])
      (if (or (fx< seq 0) (fx<= seq (fx- *allocation-count* allocation-kept)))
          most
          (let ([i (fxmodulo seq allocation-kept)])
            (if (fx<= (fxvector-ref allocation-at i) ns)
                most
                (loop (fx- seq 1)
                      (fxmax most (fxvector-ref allocation-pause i))))))))

  ;; Writes the row for now: each generation's bytes, what Chez holds
  ;; from the system, what the process holds in memory (0 where the system
  ;; doesn't say), the GPU bytes made, the collections so far, and the
  ;; longest pause since the row before.
  (define (allocation-hours-row!)
    (let* ([v *allocation-hours*] [n *allocation-hours-count*]
           [row (lambda (n)
                  (fx* allocation-hours-width
                       (fxmodulo n allocation-hours-kept)))]
           [at (row n)]
           [since (if (fx> n 0) (fxvector-ref v (row (fx- n 1))) 0)])
      (fxvector-set! v at (now-ns))
      (do ([g 0 (fx+ g 1)]) ((fx= g allocation-generations))
        (fxvector-set! v (fx+ at 1 g) (collector-generation-bytes g)))
      (fxvector-set! v (fx+ at 6) (current-memory-bytes))
      (fxvector-set! v (fx+ at 7) (or (platform-process-bytes) 0))
      (fxvector-set! v (fx+ at 8) *gpu-bytes-made*)
      (fxvector-set! v (fx+ at 9) (collections))
      (fxvector-set! v (fx+ at 10) (allocation-longest-since since))
      (set! *allocation-hours-count* (fx+ n 1))))

  ;; A row now, and one a minute from then on.
  (define (allocation-hours-tick!)
    (allocation-hours-row!)
    (after 60000 (lambda () (allocation-hours-tick!))))

  ;; The first row comes ten seconds after the world loads, once its boot
  ;; has settled into the oldest generation.
  (at-load-once (after 10000 (lambda () (allocation-hours-tick!))))

  ;; Returns how many rows the hours have had in all.
  (define (allocation-hours-count) *allocation-hours-count*)

  ;; Returns a field's values over the rows kept, the oldest first: at,
  ;; when the row was written (ns); 0 to 4, a generation's bytes; memory,
  ;; what Chez holds from the system; process, what the process holds in
  ;; memory; gpu, the GPU bytes made; collections, how many so far; pause,
  ;; the longest that minute (ns).
  (define (allocation-hours field)
    (let* ([k (let loop ([fs allocation-hours-fields] [k 0])
                (cond [(null? fs) (errorf 'allocation-hours
                                          "~s is no field of the hours"
                                          field)]
                      [(eqv? (car fs) field) k]
                      [else (loop (cdr fs) (+ k 1))]))]
           [n *allocation-hours-count*]
           [kept (min n allocation-hours-kept)])
      (map (lambda (j)
             (fxvector-ref *allocation-hours*
                           (+ k (* allocation-hours-width
                                   (modulo (+ (- n kept) j)
                                           allocation-hours-kept)))))
           (iota kept))))

  ;; Returns how fast a field grew, in bytes a day, over the rows of the
  ;; last minutes (all that are kept, by default): the slope of the line
  ;; that fits them best, or #f for fewer than two rows.
  (define allocation-hours-slope
    (case-lambda
      [(field) (allocation-hours-slope field allocation-hours-kept)]
      [(field minutes)
       (let* ([ats (allocation-hours 'at)] [ys (allocation-hours field)]
              [skip (max 0 (- (length ats) minutes))]
              [ats (list-tail ats skip)] [ys (list-tail ys skip)]
              [n (length ats)])
         (and (> n 1)
              (let* ([days (map (lambda (at) (/ (- at (car ats)) 864e11))
                                ats)]
                     [mx (/ (apply + days) n)]
                     [my (/ (apply + ys) n 1.0)]
                     [sxx (apply + (map (lambda (x) (expt (- x mx) 2))
                                        days))])
                (and (> sxx 0)
                     (/ (apply + (map (lambda (x y) (* (- x mx) (- y my)))
                                      days ys))
                        sxx)))))]))

  ;;; ---------------------------------------------------------------- the
  ;;; counts: how often each line of a counted library runs. A library
  ;;; switched on is evaluated again by a reload, its code compiled to
  ;;; count how often each of its expressions runs ((schevana reload),
  ;;; with Chez's compile-profile). The counters are read here and cleared,
  ;;; at most once a second, into the runs of each expression since its
  ;;; library's counting began. A line's runs are those of the expression
  ;;; on it that ran most. The counters of the code that a reload replaced
  ;;; stay at 0 once cleared, and go with that code.

  ;; The libraries asked to be counted.
  (define-state *allocation-count-asked* '())
  ;; For each counted library's file, by its path: each expression's line
  ;; and runs, by where it begins (a character's position in the file).
  (define-state *allocation-counts* (make-hashtable string-hash string=?))
  ;; ((name . ticks) ...): when each library's counting began, in ticks
  (define-state *allocation-counted-since* '())
  ;; when the counters were last read (now-ns), and the ticks then
  (define-state *allocation-counts-read-at* 0)
  (define-state *allocation-counts-tick* 0)
  ;; Where each line of a file begins, by the descriptor of the file as
  ;; it was loaded: #f when the file has changed since.
  (define-state *allocation-line-starts* (make-weak-eq-hashtable))

  ;; Returns where each line of sfd's file begins, as an fxvector of
  ;; positions, or #f when the file is not as it was loaded.
  (define (allocation-line-starts sfd)
    (if (eq-hashtable-contains? *allocation-line-starts* sfd)
        (eq-hashtable-ref *allocation-line-starts* sfd #f)
        (let ([starts (let ([p (open-source-file sfd)])
                        (and p
                             (let loop ([i 0] [acc '(0)])
                               (let ([c (read-char p)])
                                 (cond [(eof-object? c)
                                        (close-port p)
                                        (list->fxvector (reverse acc))]
                                       [(char=? c #\newline)
                                        (loop (+ i 1) (cons (+ i 1) acc))]
                                       [else (loop (+ i 1) acc)])))))])
          (eq-hashtable-set! *allocation-line-starts* sfd starts)
          starts)))

  ;; Returns the line, from 1, that position bfp of sfd's file is on, or
  ;; #f when the file is not as it was loaded.
  (define (allocation-line sfd bfp)
    (let ([starts (allocation-line-starts sfd)])
      (and starts
           (let search ([lo 0] [hi (fxvector-length starts)])
             (if (fx= (fx- hi lo) 1)
                 (fx+ lo 1)
                 (let ([mid (fxquotient (fx+ lo hi) 2)])
                   (if (fx<= (fxvector-ref starts mid) bfp)
                       (search mid hi)
                       (search lo mid))))))))

  ;; Returns the counted libraries' files, ((path . name) ...).
  (define (allocation-counted-files)
    (map (lambda (name) (cons (reload-source name) name)) (reload-counted)))

  ;; Returns the counters' runs since they were last cleared, for the
  ;; counted libraries' files: ((path (bfp line . runs) ...) ...), with
  ;; only the expressions that ran; and clears them.
  (define (allocation-counters-take!)
    (let ([files (allocation-counted-files)] [found '()])
      (for-each
       (lambda (e)
         (when (> (cdr e) 0)
           (let* ([so (car e)] [sfd (source-object-sfd so)]
                  [path (and sfd (source-file-descriptor-path sfd))]
                  [file (and path (assoc path files))])
             (when file
               (let ([at (assoc path found)]
                     [entry (cons* (source-object-bfp so)
                                   (allocation-line sfd
                                                    (source-object-bfp so))
                                   (cdr e))])
                 (if at
                     (set-cdr! at (cons entry (cdr at)))
                     (set! found (cons (list path entry) found))))))))
       (profile-dump))
      (profile-clear)
      (profile-release-counters)
      found))

  ;; Reads the counters into each counted library's runs, and clears them.
  (define (allocation-counts-read!)
    (for-each (lambda (file)
                (let ([table (or (hashtable-ref *allocation-counts* (car file)
                                                #f)
                                 (let ([t (make-eqv-hashtable)])
                                   (hashtable-set! *allocation-counts*
                                                   (car file) t)
                                   t))])
                  (for-each (lambda (entry)
                              (let ([old (hashtable-ref table (car entry)
                                                        #f)])
                                (if old
                                    (set-cdr! old (+ (cdr old) (cddr entry)))
                                    (hashtable-set! table (car entry)
                                                    (cdr entry)))))
                            (cdr file))))
              (allocation-counters-take!))
    (set! *allocation-counts-tick* (pacer-ticks))
    (set! *allocation-counts-read-at* (now-ns)))

  ;; Returns each line's runs, of expressions' ((line . runs) ...): the
  ;; most of the expressions on it, as ((line . runs) ...) in order.
  (define (allocation-by-line expressions)
    (let ([lines (make-eqv-hashtable)])
      (for-each (lambda (e)
                  (when (car e)
                    (hashtable-update! lines (car e)
                                       (lambda (n) (max n (cdr e)))
                                       0)))
                expressions)
      (let-values ([(ks vs) (hashtable-entries lines)])
        (sort (lambda (a b) (< (car a) (car b)))
              (map cons (vector->list ks) (vector->list vs))))))

  ;; (allocation-count-library! '(schevana desktop taskbar) #t) has the
  ;; taskbar's code count how often each of its lines runs, from now on;
  ;; #f stops it. Either way a reload evaluates the library again (and
  ;; every library that imports it, plain), as a process, which holds the
  ;; world still while it runs: some 80 ms for the taskbar, 2 s for the ui
  ;; kit, which most of the world imports. A closure made before keeps the
  ;; code it was made with, so a window opened before counts nothing until
  ;; it is opened again. Only the library edition counts; and core0's
  ;; libraries change only with a restart.
  (define (allocation-count-library! name on?)
    (unless (and (list? name) (reload-source name))
      (errorf 'allocation-count-library! "~s is no library from a file"
              name))
    (set! *allocation-count-asked*
      (let ([others (remove name *allocation-count-asked*)])
        (if on? (cons name others) others)))
    (reload-count! *allocation-count-asked*)
    (spawn "count lines" (lambda () (reload!))
           (lambda (status value)
             (allocation-counts-read!)
             (hashtable-delete! *allocation-counts* (reload-source name))
             (set! *allocation-counted-since*
               (let ([rest (remp (lambda (e) (equal? (car e) name))
                                 *allocation-counted-since*)])
                 (if (member name (reload-counted))
                     (cons (cons name (pacer-ticks)) rest)
                     rest)))
             (when (and on? (eq? status 'ok)
                        (not (member name (reload-counted))))
               (notify (format "~s isn't counted: only the library edition \
                                counts a library's lines, and core0's \
                                change only with a restart"
                               name))))))

  ;; Returns the libraries whose lines are counted now.
  (define (allocation-counted-libraries) (reload-counted))

  ;; Returns the libraries loaded from a file, those whose lines may be
  ;; counted, as ((name . file) ...) in the order of their names.
  (define (allocation-libraries)
    (let ([all (filter cdr
                       (map (lambda (ref)
                              (let ([name (filter symbol? ref)])
                                (cons name (reload-source name))))
                            (library-list)))])
      (map cdr
           (sort (lambda (a b) (string<? (car a) (car b)))
                 (map (lambda (l) (cons (format "~s" (car l)) l)) all)))))

  ;; Returns how often each line of library name ran since its counting
  ;; began, and in how many ticks: ((ticks . n) (lines (line . runs) ...)),
  ;; the lines that ran, in order; or #f when name isn't counted. The
  ;; counters are read at most once a second.
  (define (allocation-line-counts name)
    (and (member name (reload-counted))
         (begin
           (when (> (- (now-ns) *allocation-counts-read-at*) 1000000000)
             (allocation-counts-read!))
           (let ([table (hashtable-ref *allocation-counts* (reload-source name)
                                       #f)]
                 [since (let ([e (assoc name *allocation-counted-since*)])
                          (if e (cdr e) *allocation-counts-tick*))])
             `((ticks . ,(max 0 (- *allocation-counts-tick* since)))
               (lines . ,(if table
                             (allocation-by-line
                              (vector->list (hashtable-values table)))
                             '())))))))

  ;;; ---------------------------------------------------------------- the
  ;;; probe: one piece of code run again and again, for exactly what it
  ;;; allocates, the least of n runs after two that warm it up, and how
  ;;; often each line of a counted library ran in those n.

  ;; The list that a draw probed records into, made at the first probe; it
  ;; is never shown.
  (define-state *allocation-probe-list* #f)

  ;; Returns what thunk allocates and takes, called n times after two
  ;; calls not counted: ((runs . n) (least . bytes) (median . bytes) (most
  ;; . bytes) (fastest . ns) (lines (name (line . runs) ...) ...)), the
  ;; lines being those of the counted libraries that ran in the n calls,
  ;; with their runs in all; or ((error . text)) when thunk raised. The
  ;; bytes are every thread's, so the least is the one to go by.
  (define (allocation-probe thunk n)
    (guard (c [#t `((error . ,(if (condition? c)
                                  (condition->string c)
                                  (format "~s" c))))])
      (allocation-counts-read!)
      (thunk)
      (thunk)
      (allocation-counters-take!)
      (let loop ([i 0] [bytes '()] [fastest #f])
        (if (< i n)
            (let* ([t (now-ns)] [a (allocation-clock)])
              (thunk)
              (let ([d (- (allocation-clock) a)] [ns (- (now-ns) t)])
                (loop (+ i 1) (cons d bytes)
                      (if fastest (min fastest ns) ns))))
            (let ([counted (allocation-counted-files)]
                  [sorted (sort < bytes)])
              `((runs . ,n)
                (least . ,(if (null? sorted) 0 (car sorted)))
                (median . ,(if (null? sorted)
                               0
                               (list-ref sorted (quotient n 2))))
                (most . ,(if (null? sorted) 0 (car (reverse sorted))))
                (fastest . ,(or fastest 0))
                (lines . ,(map (lambda (file)
                                 (cons (cdr (assoc (car file) counted))
                                       (allocation-by-line
                                        (map cdr (cdr file)))))
                               (allocation-counters-take!)))))))))

  ;; Returns what one draw of what allocates, as allocation-probe does: a
  ;; window's (its draw handler, at its size) or a surface's, by name
  ;; ('taskbar), each recorded into a list that nothing shows.
  (define (allocation-probe-draw what n)
    (unless *allocation-probe-list*
      (set! *allocation-probe-list* (gpu-list-new)))
    (let ([l *allocation-probe-list*])
      (allocation-probe
       (cond
         [(window? what)
          (let-values ([(w h) (window-content-size what)])
            (lambda ()
              (record-list! l (lambda () (window-call what 'draw w h)))))]
         [(and (symbol? what) (find-surface what))
          => (lambda (s)
               (lambda ()
                 (record-list! l (lambda () (surface-call s surface-draw)))))]
         [else (errorf 'allocation-probe-draw
                       "~s is neither a window nor a surface's name" what)])
       n))))
