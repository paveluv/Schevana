;;; (schevana apps allocations) — Allocations: what the heap is doing, as a
;;; picture that moves. Bytes are born at the top of the Column, in the
;;; young generation; most are gone at the next collection, and the few
;;; that are kept sink a generation at a time to where the world rests. The
;;; Flow, along the bottom, has a bar for each tick, as tall as what the
;;; tick allocated and banded by who, with the collections over it. Who
;;; lists who allocates, Where shows which procedures do (the tap's call
;;; paths as a flame, a table, and the source), and Collections has the
;;; log of collections.
;;;
;;; All of it is the profiler's and the allocation service's data
;;; ((schevana services profile), (schevana services allocation)), which a
;;; REPL reads too. While the window is open, the allocation tap records.

(library (schevana apps allocations)
  (export allocations)
  (import (chezscheme)
          (only (schevana base) library-layer)
          (only (schevana core) *windows* alpha clipboard-set!
                collector-generation-bytes define-app draw-line draw-text
                fill-box font-char-width font-line-height invalidate! now-ms
                now-ns open-window pacer-period surfaces window-app
                window-frame-soon! window-id window-title window? with-halves)
          (only (schevana kits ui) make-ui ui-bar-chart-bar ui-begin!
                ui-button ui-button-size ui-checkbox ui-checkbox-size
                ui-draw-cell ui-draw-label ui-draw-legend ui-draw-sparkline
                ui-draw-surface ui-end! ui-flame ui-frame ui-handlers
                ui-icon-grid
                ui-icon-ink ui-legend-size ui-pad ui-source ui-stream
                ui-stream-new ui-stream-release! ui-stream-send! ui-table
                ui-table-room
                ui-table-row-height ui-tabs ui-tabs-size ui-text-y
                ui-toolbar ui-treemap)
          (only (schevana services allocation) allocation-census
                allocation-census! allocation-census-grown
                allocation-census-mark! allocation-collection
                allocation-collection-count allocation-count-library!
                allocation-counted-libraries allocation-hours
                allocation-hours-count allocation-hours-slope
                allocation-libraries allocation-line-counts
                allocation-paths allocation-places allocation-probe-draw
                allocation-record! allocation-recording? allocation-young)
          (only (schevana services profile) profile-newest-tick profile-ns-label
                profile-oldest-tick profile-on? profile-subject-label
                profile-subject? profile-tick-kept? profile-tick-late?
                profile-tick-kind-bytes profile-tick-ns profile-tick-ref
                profile-tick-subject-bytes profile-ticks-subjects))

  (library-layer apps)

  ;; Returns a count of bytes as a person reads it: "812 B", "12.4 KB". A
  ;; text is kept by what it shows (allocations-bytes-key), so that a view
  ;; drawn again, or a count that shows the same, makes none.
  (define (allocations-bytes-text n)
    (if (and (fixnum? n) (fx<= 0 n (expt 2 50)))
        (allocations-kept-text (allocations-bytes-key n))
        (cond [(< n 1024) (format "~a B" n)]
              [(< n 1048576) (format "~,1f KB" (/ n 1024.0))]
              [(< n 1073741824) (format "~,1f MB" (/ n 1048576.0))]
              [else (format "~,2f GB" (/ n 1073741824.0))])))

  ;; Returns what a count of bytes n, a fixnum, shows, as a fixnum: its unit
  ;; in the low two bits (B, KB, MB or GB) and over them the count in that
  ;; unit, rounded to a tenth (a hundredth of a GB); and below 0, a change
  ;; that shows less (allocations-change-text).
  (define (allocations-bytes-key n)
    (cond [(fx< n 1024) (fx* 4 n)]
          [(fx< n 1048576)
           (fx+ 1 (fx* 4 (fxquotient (fx+ (fx* n 10) 512) 1024)))]
          [(fx< n 1073741824)
           (fx+ 2 (fx* 4 (fxquotient (fx+ (fx* n 10) 524288) 1048576)))]
          [else
           (fx+ 3 (fx* 4 (fxquotient (fx+ (fx* n 100) 536870912)
                                     1073741824)))]))

  ;; The texts that keys stand for, made the first time: a cache.
  (define allocations-texts (make-eqv-hashtable))

  (define (allocations-kept-text key)
    (or (hashtable-ref allocations-texts key #f)
        (let ([text (allocations-key-text key)])
          (when (> (hashtable-size allocations-texts) 50000)
            (hashtable-clear! allocations-texts))
          (hashtable-set! allocations-texts key text)
          text)))

  ;; Returns the text a key of allocations-bytes-key stands for; with 1 << 59
  ;; added, the change that shows that much more, and below 0 less.
  (define (allocations-key-text key)
    (cond
      [(fx< key 0)
       (string-append "−" (allocations-key-text (fxnot key)))]
      [(fx>= key (fxsll 1 59))
       (string-append "+" (allocations-key-text (fx- key (fxsll 1 59))))]
      [else
       (let ([v (fxsra key 2)])
         (case (fxand key 3)
           [(0) (format "~a B" v)]
           [(1) (format "~a.~a KB" (fxquotient v 10) (fxremainder v 10))]
           [(2) (format "~a.~a MB" (fxquotient v 10) (fxremainder v 10))]
           [else (format "~a.~a~a GB" (fxquotient v 100)
                         (fxquotient (fxremainder v 100) 10)
                         (fxremainder v 10))]))]))

  ;; Returns a span as a person reads it, key and part as the tap has
  ;; them: a window's title or a process's name, a surface's name, and
  ;; the part where it is a name.
  (define (allocations-span-label key part)
    (string-append
     (cond [(not key) "outside a span"]
           [(fixnum? key)
            (profile-subject-label
             (cons (if (eq? part #t) 'process 'window) key))]
           [(profile-subject? key) (profile-subject-label key)]
           [else (format "~a" key)])
     (if (and part (symbol? part)) (format ", ~a" part) "")))

  ;; Returns the label of a node of the tap's tree (allocation-paths).
  (define (allocations-node-label node)
    (let ([what (car node)])
      (cond [(not what) "all"]
            [(symbol? what) "…"]
            [(eq? (car what) 'span)
             (allocations-span-label (cadr what) (cddr what))]
            [else (or (car what) "(no name)")])))

  ;; Returns the tap's tree with each span's ways in cut short: under a
  ;; span, the callers that only lead on (one callee each, and no sample
  ;; of their own: the loop, the guards, a handler's call) are left out,
  ;; down to the first procedure that allocates or calls two. A flame's
  ;; few rows then begin where the paths part.
  (define (allocations-trim tree)
    (define (lead node)
      (if (and (= (cadr node) 0) (pair? (cddddr node))
               (null? (cdr (cddddr node))))
          (lead (car (cddddr node)))
          node))
    (cons* (car tree) (cadr tree) (caddr tree) (cadddr tree)
           (map (lambda (span)
                  (cons* (car span) (cadr span) (caddr span) (cadddr span)
                         (map lead (cddddr span))))
                (cddddr tree))))

  ;; Returns a file's name and a line as "draw.sls:670", or "" for none.
  (define (allocations-place-text file line)
    (cond [(not file) ""]
          [line (format "~a:~a" (path-last file) line)]
          [else (path-last file)]))

  ;; Returns the lines of file as a vector, or #f when it can't be read.
  (define (allocations-file-lines file)
    (guard (c [#t #f])
      (call-with-input-file file
        (lambda (port)
          (let loop ([acc '()])
            (let ([line (get-line port)])
              (if (eof-object? line)
                  (list->vector (reverse acc))
                  (loop (cons line acc)))))))))

  ;; Returns a change of bytes as a person reads it, signed: "+2.0 MB",
  ;; "−812 B", or "–" for none.
  (define (allocations-change-text n)
    (cond [(or (not n) (= n 0)) "–"]
          [(and (fixnum? n) (fx<= (- (expt 2 50)) n (expt 2 50)))
           (allocations-kept-text
            (if (fx> n 0)
                (fx+ (fxsll 1 59) (allocations-bytes-key n))
                (fxnot (allocations-bytes-key (fx- n)))))]
          [(> n 0) (string-append "+" (allocations-bytes-text n))]
          [else (string-append "−" (allocations-bytes-text (- n)))]))

  ;; Returns how long ago ns, on now-ns's clock, was: "12 s ago".
  (define (allocations-ago ns)
    (let ([s (quotient (max 0 (- (now-ns) ns)) 1000000000)])
      (cond [(< s 60) (format "~a s ago" s)]
            [(< s 3600) (format "~a min ago" (quotient s 60))]
            [else (format "~a h ago" (quotient s 3600))])))

  ;; Returns the leaves of a census's tree of owners as ((path . node) ...),
  ;; the heaviest first, a path being the labels from the heap down.
  (define (allocations-owner-leaves tree)
    (sort (lambda (a b) (> (cadr (cdr a)) (cadr (cdr b))))
          (let walk ([node tree] [path '()])
            (let ([path (append path (list (car node)))])
              (if (null? (cddr node))
                  (list (cons path node))
                  (apply append
                         (map (lambda (c) (walk c path)) (cddr node))))))))

  ;; Returns a census's kinds as a tree, for the treemap: the heap, and
  ;; under it a node (name bytes) for each kind.
  (define (allocations-kind-tree census)
    (let ([kinds (cdr (assq 'kinds census))])
      (cons* "heap" (apply + (map caddr kinds))
             (map (lambda (k) (list (format "~a" (car k)) (caddr k)))
                  kinds))))

  ;; Returns at most n of values, evenly picked, the first and the last
  ;; among them.
  (define (allocations-thin values n)
    (let ([len (length values)])
      (if (<= len n)
          values
          (let ([v (list->vector values)])
            (map (lambda (i) (vector-ref v (quotient (* i (- len 1)) (- n 1))))
                 (iota n))))))

  ;; Returns a whole number with its thousands set apart: "38,000".
  (define (allocations-figure n)
    (let loop ([s (number->string n)] [acc ""])
      (if (<= (string-length s) 3)
          (string-append s acc)
          (loop (substring s 0 (- (string-length s) 3))
                (string-append "," (substring s (- (string-length s) 3)
                                              (string-length s))
                               acc)))))

  ;; Returns what a check allows a draw that allocated least at a probe: a
  ;; quarter more, rounded up to two figures, so that it holds on another
  ;; machine and under the other Chez; nothing stays nothing.
  (define (allocations-budget least)
    (if (<= least 0)
        0
        (let* ([more (ceiling (* least 5/4))]
               [unit (expt 10 (max 0 (- (string-length (number->string more))
                                        2)))])
          (* unit (ceiling (/ more unit))))))

  ;; Returns what a probe draws, as a person reads it: a window's title, or
  ;; a surface's name.
  (define (allocations-what-label what)
    (if (window? what) (window-title what) (symbol->string what)))

  ;; Returns the draw of what a probe draws, as a sentence names it: "Clock's
  ;; draw", "the taskbar's draw".
  (define (allocations-draw-name what)
    (if (window? what)
        (format "~a's draw" (window-title what))
        (format "the ~a's draw" what)))

  ;; Returns text with its first letter a capital.
  (define (allocations-capital text)
    (if (= (string-length text) 0)
        text
        (string-append (string (char-upcase (string-ref text 0)))
                       (substring text 1 (string-length text)))))

  ;; Returns text without the blanks it begins with.
  (define (allocations-trim-left text)
    (let loop ([i 0])
      (if (and (< i (string-length text))
               (char-whitespace? (string-ref text i)))
          (loop (+ i 1))
          (substring text i (string-length text)))))

  ;; Returns a short time as a person reads it: "27 µs", "1.4 ms".
  (define (allocations-ns-text ns)
    (cond [(< ns 1000) (format "~a ns" ns)]
          [(< ns 1000000) (format "~a µs" (round (/ ns 1000)))]
          [else (format "~,1f ms" (/ ns 1e6))]))

  ;; Returns the text of a check that what's draw allocates no more than a
  ;; little over least, its least at a probe, for a test to keep: an app's
  ;; window is opened for it by its app's name, and closed again; another
  ;; window is found by its title.
  (define (allocations-check-text what least)
    (let* ([budget (allocations-budget least)]
           [head (format "(check \"~a allocates at most ~a bytes \\\n        \
                          (~a when probed)\"\n"
                         (allocations-draw-name what)
                         (allocations-figure budget)
                         (allocations-figure least))])
      (cond
        [(not (window? what))
         (format "~a       (<= (cdr (assq 'least (allocation-probe-draw '~a \
                  20)))\n           ~a))"
                 head what budget)]
        [(window-app what)
         (format "~a       (let* ([win (app-launch! '~a)]\n              \
                  [least (cdr (assq 'least (allocation-probe-draw win \
                  20)))])\n         (close-window! win)\n         (<= least \
                  ~a)))"
                 head (window-app what) budget)]
        [else
         (format "~a       (let ([win (find (lambda (w)\n                     \
                  (string=? (window-title w) ~s))\n                   \
                  (windows))])\n         (<= (cdr (assq 'least \
                  (allocation-probe-draw win 20)))\n             ~a)))"
                 head (window-title what) budget)])))

  ;; Returns runs over ticks as a person reads it: "7.4", or "372".
  (define (allocations-runs-text runs ticks)
    (let ([r (if (> ticks 0) (/ runs ticks) runs)])
      (if (< r 100) (format "~,1f" (inexact r)) (format "~a" (round r)))))

  ;; The rows of Hours: a field of the hours, its name, and what it counts.
  (define allocations-hours-rows
    '((0 "young" bytes)
      (1 "generation 1" bytes)
      (2 "generation 2" bytes)
      (3 "generation 3" bytes)
      (4 "generation 4" bytes)
      (memory "what Chez holds" bytes)
      (process "the process" bytes)
      (gpu "GPU bytes made" bytes)
      (pause "the longest pause" ns)))

  ;; The Flow's bands, from the bottom up: who allocated a tick's bytes.
  (define allocations-draw-bands
    '((chart-1 . "windows")
      (chart-3 . "processes")
      (chart-5 . "surfaces")
      (chart-8 . "the loop and the rest")))

  ;; The Flow's strips: a collection, the stronger the longer its pause; a
  ;; request for one held off till the frame was out; a tick that came
  ;; late.
  (define allocations-draw-strips
    '(("collected" chart-level-1 chart-level-2 chart-level-3 chart-level-4
                   chart-level-5 chart-level-6 chart-level-7 chart-level-8)
      ("held" chart-mark)
      ("late" chart-flag)))

  ;; A collection's level on its strip, 1 to 8: faint however short, and
  ;; the strongest from 2 ms on.
  (define (allocations-pause-level ns)
    (+ 1 (quotient (* 7 (min (max ns 0) 2000000)) 2000000)))

  ;; How many ticks the Flow keeps, and the most a bar can stand for.
  (define allocations-flow-rows 4096)
  (define allocations-bar-most 100000000)

  ;; Fills row, a vector of four, with the bytes of tick seq by band: the
  ;; windows', the processes', the surfaces', and what no window, process or
  ;; surface was charged (the loop's own spans, the collector), read in
  ;; place.
  (define (allocations-tick-bands! row seq)
    (vector-set! row 0 (profile-tick-kind-bytes seq 'window))
    (vector-set! row 1 (profile-tick-kind-bytes seq 'process))
    (vector-set! row 2 (profile-tick-kind-bytes seq 'surface))
    (vector-set! row 3
                 (max 0 (- (- (profile-tick-ref seq 'allocated)
                              (vector-ref row 0) (vector-ref row 1))
                           (vector-ref row 2)))))

  ;; Returns the ticks from seq back, at most n of them, the newest first.
  (define (allocations-ticks seq n)
    (let loop ([seq seq] [n n] [acc '()])
      (if (and (> n 0) seq (profile-tick-kept? seq))
          (loop (- seq 1) (- n 1) (cons seq acc))
          (reverse acc))))

  ;; Returns the top of a chart of the first n numbers of ns, an fxvector
  ;; that it sorts in place: the least power of two, 64 KB at least, that
  ;; all but the largest twentieth of them fit under with a quarter to
  ;; spare. So it stays put while bars come and go, and one huge bar among
  ;; them is cut off and doesn't flatten the rest.
  (define (allocations-top! ns n)
    (do ([i 1 (fx+ i 1)]) ((fx>= i n))   ; a few hundred: sorted by insertion
      (let ([v (fxvector-ref ns i)])
        (let shift ([j i])
          (if (and (fx> j 0) (fx> (fxvector-ref ns (fx- j 1)) v))
              (begin (fxvector-set! ns j (fxvector-ref ns (fx- j 1)))
                     (shift (fx- j 1)))
              (fxvector-set! ns j v)))))
    (let ([v (if (fx= n 0)
                 0
                 (fxvector-ref ns (fxquotient (fx* 19 (fx- n 1)) 20)))])
      (let loop ([top 65536])
        (if (>= top (quotient (* 5 v) 4)) top (loop (* 2 top))))))

  ;; Places the collections logged from seq cursor on on the ticks they
  ;; ended in, up to tick newest: marks gets, by tick, the longest pause
  ;; (ns) of its collections and how many requests they had held off,
  ;; (pause . held). A collection goes to the first tick whose end is not
  ;; before its own. Returns the next collection to place: one that ended
  ;; after newest waits for its tick.
  (define (allocations-place! marks cursor newest)
    (let ([count (allocation-collection-count)])
      (let next ([cursor cursor])
        (let ([c (and (< cursor count) (allocation-collection cursor))])
          (cond
            [(>= cursor count) cursor]
            [(not c) (next (+ cursor 1))]
            [(> (cdr (assq 'at c)) (profile-tick-ns newest 'end)) cursor]
            [else
             (let find ([seq newest])
               (if (and (profile-tick-kept? (- seq 1))
                        (>= (profile-tick-ns (- seq 1) 'end)
                            (cdr (assq 'at c))))
                   (find (- seq 1))
                   (let ([m (hashtable-ref marks seq '(0 . 0))])
                     (hashtable-set!
                      marks seq
                      (cons (max (car m) (cdr (assq 'pause c)))
                            (+ (cdr m) (cdr (assq 'held c))))))))
             (next (+ cursor 1))])))))

  ;; The heap's layers, from the top down: its name, and its color, the
  ;; older the stronger.
  (define allocations-draw-layers
    '(("young" . chart-level-2)
      ("1" . chart-level-3)
      ("2" . chart-level-4)
      ("3" . chart-level-5)
      ("4" . chart-level-7)
      ("static" . chart-level-8)))

  ;; Draws the heap as strata: the young generation at the top, a tank
  ;; that fills to the line at which the collector is asked (held, while
  ;; a frame turn holds its collection off), then generations 1 to 4 and
  ;; the static one, each as thick as the root of its bytes, so that 2 MB
  ;; and 200 MB both show. sizes, an fxvector of 6, and roots, an flvector
  ;; of 7, are the window's own, filled again, so that a draw allocates
  ;; nothing.
  (define (allocations-draw-column x y w h sizes roots)
    (let-values ([(bytes limit) (allocation-young)])
      (fxvector-set! sizes 0 bytes)
      (do ([g 1 (fx+ g 1)]) ((fx= g 5))
        (fxvector-set! sizes g (collector-generation-bytes g)))
      (fxvector-set! sizes 5 (let ([b (bytes-allocated 'static)])
                               (if (fixnum? b) b 0)))
      ;; each layer's root, of its room: the tank is as tall as its limit,
      ;; or as what it holds past it; and in the last slot, their sum
      (flvector-set! roots 6 0.0)
      (do ([i 0 (fx+ i 1)]) ((fx= i 6))
        (let ([r (flsqrt (fixnum->flonum
                          (fxmax 1 (if (fx= i 0)
                                       (fxmax bytes (or limit 0))
                                       (fxvector-ref sizes i)))))])
          (flvector-set! roots i r)
          (flvector-set! roots 6 (fl+ (flvector-ref roots 6) r))))
      (let* ([line (font-line-height 'ui-small)]
             [least (+ (* 2 line) 6)]
             [free (max 0 (- h (* 6 least)))]
             [lw (quotient w 2)] [sx (+ x lw)] [sw (- w lw)])
        (let each ([layers allocations-draw-layers] [i 0] [ly y])
          (unless (null? layers)
            (let ([lh (fx+ least
                           (flonum->fixnum
                            (flfloor (fl/ (fl* (fixnum->flonum free)
                                               (flvector-ref roots i))
                                          (flvector-ref roots 6)))))]
                  [color (cdar layers)]
                  [size (fxvector-ref sizes i)])
              (draw-text x (ui-text-y (+ ly 2) 'ui-small)
                         (if (and (fx= i 0) (not limit))
                             "young, held"
                             (caar layers))
                         'text-dim 'ui-small)
              (draw-text x (ui-text-y (+ ly 2 line) 'ui-small)
                         (allocations-bytes-text size) 'text 'ui-small)
              (if (fx= i 0)
                  ;; the tank: its level, and its limit as its top edge,
                  ;; along the middle of its first row of pixels
                  (let* ([room (fxmax bytes (or limit 0))]
                         [level (if (> room 0)
                                    (quotient (* (- lh 2) size) room)
                                    0)])
                    (fill-box sx (- (+ ly lh) 1 level) sw level color)
                    (with-halves (0 1)
                      (draw-line sx ly (+ sx sw) ly
                                 (if limit 'chart-rule 'chart-flag))))
                  (fill-box sx (+ ly 1) sw (- lh 1) color))
              (each (cdr layers) (fx+ i 1) (+ ly lh))))))))

  ;; The app's icon: strata, the deeper the denser.
  (define (allocations-draw-icon x y s flags)
    (define (ink c) (ui-icon-ink flags c))
    (ui-icon-grid (x y s)
      (fill-box 4 4 16 4 (ink (alpha 'cyan 0.25)))
      (fill-box 4 9 16 4 (ink (alpha 'cyan 0.5)))
      (fill-box 4 14 16 6 (ink 'cyan))
      (draw-line 4 3.5 20 3.5 (ink 'text) 1.25)))

  ;; The Flow's stack: its columns, from the bottom up, in its bands'
  ;; colors (allocations-draw-bands).
  (define allocations-flow-stack
    '((0 . chart-1)
      (1 . chart-3)
      (2 . chart-5)
      (3 . chart-8)))

  ;; The views, as the tabs show them.
  (define allocations-tabs
    '(("Who" . who)
      ("Where" . where)
      ("Collections" . collections)
      ("Heap" . heap)
      ("Hours" . hours)
      ("Probe" . probe)
      ("Lines" . lines)))
  (define allocations-tab-labels (map car allocations-tabs))
  (define allocations-heap-tabs
    '(("By owner" . owner)
      ("By kind" . kind)))
  (define allocations-heap-labels (map car allocations-heap-tabs))

  ;; Sets the size of item, a toolbar's (w h draw).
  (define (allocations-size! item w h)
    (set-car! item w)
    (set-car! (cdr item) h))

  ;; Returns a procedure of a width that returns (make w), made again only
  ;; when the width changes: a table's columns, of which a draw then makes
  ;; none.
  (define (allocations-by-width make)
    (let ([at #f] [made #f])
      (lambda (w)
        (unless (eqv? w at)
          (set! at w)
          (set! made (make w)))
        made)))

  ;; Returns the second now-ns is in: what a text that says how long ago
  ;; something was is made again by.
  (define (allocations-second) (quotient (now-ns) 1000000000))

  ;; Returns Where's row of a procedure, as allocation-places gives it: its
  ;; name, file and line, self, own and total bytes, and its cells' texts.
  (define (allocations-place-row row)
    (let ([ref (lambda (key) (cdr (assq key row)))])
      (vector (ref 'name) (ref 'file) (ref 'line) (ref 'self) (ref 'own)
              (ref 'total)
              (or (ref 'name) "(no name)")
              (allocations-place-text (ref 'file) (ref 'line))
              (allocations-bytes-text (ref 'own))
              (allocations-bytes-text (ref 'self))
              (allocations-bytes-text (ref 'total)))))

  ;; Returns the source Where shows of a procedure whose first line is
  ;; line, among a file's lines: from two lines above it, 40 at most, with
  ;; each line's runs a tick beside it while its library is counted
  ;; (counts, or #f), as (counts lines first marked notes).
  (define (allocations-source lines line counts)
    (let* ([from (max 1 (- line 2))]
           [to (min (vector-length lines) (+ from 40))]
           [numbers (map (lambda (k) (+ from k))
                         (iota (max 0 (- to from -1))))])
      (list counts
            (map (lambda (i) (vector-ref lines (- i 1))) numbers)
            from
            (- line from)
            (map (lambda (i)
                   (let ([n (and counts
                                 (assv i (cdr (assq 'lines counts))))])
                     (and n (allocations-runs-text
                             (cdr n) (cdr (assq 'ticks counts))))))
                 numbers))))

  ;; Returns seqs, the newest first, cut short in place before the first
  ;; that is less than low.
  (define (allocations-cut! seqs low)
    (cond [(or (null? seqs) (< (car seqs) low)) '()]
          [else (let cut ([l seqs])
                  (cond [(null? (cdr l)) seqs]
                        [(< (cadr l) low) (set-cdr! l '()) seqs]
                        [else (cut (cdr l))]))]))

  ;; Returns the texts of a collection's cells in Collections, seq's, ref
  ;; reading its fields in the log, and me being core1's thread's id.
  (define (allocations-collection-texts seq ref me)
    (vector
     (number->string seq)
     (symbol->string (ref 'pass))
     (profile-ns-label (ref 'pause))
     (let ([n (ref 'allocated)]) (if n (allocations-bytes-text n) "–"))
     (allocations-bytes-text (ref 'survived))
     (let ([n (ref 'allocated)])
       (if (and n (> n 0))
           (format "~,1f%" (/ (* 100.0 (ref 'survived)) n))
           "–"))
     (if (> (ref 'held) 0) (profile-ns-label (ref 'held-ns)) "–")
     (string-append (if (eqv? (ref 'thread) me) "core1" "core0")
                    (if (ref 'loose) ", loose" ""))
     (let ([span (ref 'span)])
       (cond [(not (car span)) "–"]
             [(eq? (car span) 'gc) "the collector"]
             [else (format "~a~a" (car span)
                           (if (symbol? (cdr span))
                               (format " ~a" (cdr span))
                               ""))]))))

  ;; Returns what Heap says of a census, and of what grew since the mark.
  (define (allocations-census-text census grown)
    (format "A census ~a: ~a live; a pause of ~a, and ~a to charge the \
             owners~a"
            (allocations-ago (cdr (assq 'at census)))
            (allocations-bytes-text (cdr (assq 'bytes census)))
            (profile-ns-label (cdr (assq 'pause census)))
            (profile-ns-label (cdr (assq 'charge census)))
            (if grown
                (format "; ~a since the mark, ~a"
                        (allocations-change-text
                         (- (cdr (assq 'bytes census))
                            (cdr (assq 'bytes grown))))
                        (allocations-ago (cdr (assq 'at grown))))
                "")))

  ;; Returns what the Probe shows of what by its results, the newest
  ;; first, as #(flags text check ran notes): its label's flags and text;
  ;; the lines of a check that holds its draw to what it allocates now;
  ;; and the lines of the counted libraries that ran in its draw, the most
  ;; first, with their runs, file-of finding a library's file and lines-of
  ;; a file's lines.
  (define (allocations-probe-view what results file-of lines-of)
    (let* ([least (lambda (r) (let ([l (assq 'least r)]) (and l (cdr l))))]
           [now (and what (pair? results) (car results))]
           [before (and now (pair? (cdr results)) (least (cadr results)))]
           [label (if what (allocations-capital (allocations-draw-name what))
                      "")]
           [check (and now (least now)
                       (allocations-check-text what (least now)))]
           ;; the lines that ran most in it, (name line . runs)
           [ran (let* ([libs (if (and now (assq 'lines now))
                                 (cdr (assq 'lines now))
                                 '())]
                       [all (sort (lambda (a b) (> (cddr a) (cddr b)))
                                  (apply append
                                         (map (lambda (lib)
                                                (map (lambda (l)
                                                       (cons (car lib) l))
                                                     (cdr lib)))
                                              libs)))])
                  (list-head all (min 12 (length all))))])
      (vector
       (cond [(not now) '(hint wrap)]
             [(assq 'error now) '(error wrap)]
             [else '(wrap)])
       (cond
         [(not now)
          "Choose a window or a surface, then Probe 20 times: its draw runs \
           20 times, recorded into a list that nothing shows, for exactly \
           what it allocates, the least of the 20."]
         [(assq 'error now)
          (format "~a raised: ~a" label (cdr (assq 'error now)))]
         [else
          (format "~a, ~a runs: ~a at least (~a the median, ~a at most); ~a \
                   at fastest~a"
                  label (cdr (assq 'runs now))
                  (allocations-bytes-text (least now))
                  (allocations-bytes-text (cdr (assq 'median now)))
                  (allocations-bytes-text (cdr (assq 'most now)))
                  (allocations-ns-text (cdr (assq 'fastest now)))
                  (if before
                      (format "; at the probe before, ~a, ~a since"
                              (allocations-bytes-text before)
                              (allocations-change-text (- (least now)
                                                          before)))
                      ""))])
       (if check
           (let split ([s check] [acc '()])
             (let ([i (let find ([i 0])
                        (cond [(= i (string-length s)) #f]
                              [(char=? (string-ref s i) #\newline) i]
                              [else (find (+ i 1))]))])
               (if i
                   (split (substring s (+ i 1) (string-length s))
                          (cons (substring s 0 i) acc))
                   (reverse (cons s acc)))))
           '())
       (map (lambda (r)
              (let* ([file (file-of (car r))]
                     [lines (and file (lines-of file))])
                (format "~a:~a  ~a"
                        (if file (path-last file) (car r))
                        (cadr r)
                        (if (and lines (<= (cadr r) (vector-length lines)))
                            (vector-ref lines (- (cadr r) 1))
                            ""))))
            ran)
       (map (lambda (r)
              (allocations-runs-text (cddr r) (cdr (assq 'runs now))))
            ran))))

  ;; Returns what Lines shows of library, a name or #f, by its counts
  ;; (allocation-line-counts, or #f), whether it is being switched, the
  ;; line chosen and its file's lines, as #(text rows chosen source
  ;; switching? line-chosen): the words over its table; the lines that
  ;; ran, the most first, each as #((line . runs) texts ... ticks); the row
  ;; of the line chosen; and the source around that line, as (lines first
  ;; marked notes), or #f.
  (define (allocations-lines-view library counts switching? chosen lines)
    (let* ([ticks (if counts (cdr (assq 'ticks counts)) 0)]
           [ran (if counts
                    (let ([ran (sort (lambda (a b) (> (cdr a) (cdr b)))
                                     (cdr (assq 'lines counts)))])
                      (list-head ran (min 200 (length ran))))
                    '())]
           [rows (map (lambda (l)
                        (vector l (number->string (car l))
                                (allocations-runs-text (cdr l) ticks)
                                (if (and lines
                                         (<= (car l) (vector-length lines)))
                                    (allocations-trim-left
                                     (vector-ref lines (- (car l) 1)))
                                    "")
                                ticks))
                      ran)])
      (vector
       (cond
         [(not library)
          "Choose a library, then Count its lines: it is evaluated again, as \
           a reload does, with code that counts how often each of its lines \
           runs."]
         [switching? "Evaluating it again…"]
         [counts
          (format "Counted for ~a ticks: each line's runs a tick, the most of \
                   the expressions on it. A window opened before runs its old \
                   code until it is opened again."
                  ticks)]
         [else "Not counted."])
       rows
       (and chosen
            (find (lambda (row) (eqv? (car (vector-ref row 0)) chosen))
                  rows))
       (and lines chosen counts
            (let* ([from (max 1 (- chosen 5))]
                   [to (min (vector-length lines) (+ from 40))]
                   [numbers (map (lambda (k) (+ from k))
                                 (iota (max 0 (- to from -1))))])
              (list (map (lambda (i) (vector-ref lines (- i 1))) numbers)
                    from
                    (- chosen from)
                    (map (lambda (i)
                           (let ([n (assv i ran)])
                             (and n (allocations-runs-text (cdr n) ticks))))
                         numbers))))
       switching?
       chosen)))

  ;;; ------------------------------------------------------------------
  ;;; The window keeps what it shows from one frame to the next: each
  ;;; view's rows and their texts are made when what they show changes (a
  ;;; tick, twice a second, a collection, a census, a probe), its columns
  ;;; when its width does, and the procedures it hands the kit once, so
  ;;; that a frame that shows what the last one did allocates nothing of
  ;;; the app's own.

  (define-app (allocations) "Allocations" 'icon allocations-draw-icon
    (let ([ui (make-ui)]
          [tab 'who]          ; the view shown: who, where, collections
          [paths '(#f 0 0 0)] ; Where's tree, as allocation-paths gives it
          [places '()]        ; Where's rows: (allocations-place-row ...)
          [place #f]          ; the procedure chosen: (name file line)
          [place-row #f]      ; and its row among places
          [where-all 1]       ; the bytes sampled, for Where's tooltips
          [files (make-hashtable string-hash string=?)]   ; a file's lines
          [held #f]           ; the tick the app is held at (seq), or #f
          [selected #f]       ; Who's row chosen: a subject
          [who-row #f]        ; and its row
          [opened #f]         ; Collections' row chosen: a seq
          [last 0]            ; when Who's numbers were last made (ms),
          [last-tick #f]      ; and the newest tick then
          [who '()]           ; Who's rows: #(subject bytes calls texts ...)
          [who-span 1]        ; the ms those bytes were allocated in
          [who-all 1]         ; all that was allocated then, bytes
          [who-ticks 1]       ; how many ticks that was
          [cursor 0]          ; the next collection to place on the Flow
          [marks (make-eqv-hashtable)]    ; tick -> (pause ns . held)
          [rows (make-eqv-hashtable)]     ; a collection's alist, by seq
          [row-texts (make-eqv-hashtable)] ; and its cells' texts
          [rows-count -1]
          [seqs '()]          ; Collections' rows: seqs, the newest first
          [opened-text #f] [opened-for #f]   ; the one opened, in words
          [band-row (make-vector 4 0)] [band-seq #f]
          [flow (ui-stream-new allocations-flow-rows 4
                               allocations-draw-strips)]
          ;; the Flow's scale, its rule, keys and marks, each with what it
          ;; was made for; its newest tick and the pacer's period
          [flow-ns (make-fxvector 240 0)]
          [flow-top 65536] [flow-top-tick #f]
          [flow-rules '()] [flow-rules-top #f]
          [flow-keys allocations-draw-bands] [flow-keys-for #f]
          [flow-marked '()] [flow-marked-for #f]
          [flow-newest 0] [flow-period 1]
          ;; what the subject chosen allocated in a tick, by tick
          [share-seqs (make-fxvector allocations-flow-rows -1)]
          [share-bytes (make-fxvector allocations-flow-rows 0)]
          [share-subject #f]
          ;; the Column's numbers, filled again at each draw
          [column-sizes (make-fxvector 6 0)]
          [column-roots (make-flvector 7 0.0)]
          [bar-items #f]      ; the toolbar's items
          [by 'owner]         ; Heap's view: by owner or by kind
          [heap-row #f]       ; Heap's row chosen: a node, or a kind
          [census #f]         ; the census shown, as allocation-census was
          [grown #f]          ; what grew from the mark to that census
          [leaves '()]        ; Heap's rows by owner: #(leaf texts ...)
          [kinds '()]         ; and by kind: #(kind texts ...)
          [kind-tree #f]      ; the census's kinds as a tree
          [heap-chosen #f]    ; the row of heap-row
          [heap-all 1]        ; the census's bytes
          [heap-items #f]     ; Heap's toolbar's items
          [census-text #f] [census-text-for #f]
          [hours-seen -1]     ; the hours' count when Hours' rows were made
          [hours '()]         ; Hours' rows: #(row texts ... values)
          [hours-text #f] [hours-text-for #f]
          [probe-what #f]     ; the Probe's choice: a window, or a surface
          [probes (make-hashtable equal-hash equal?)] ; its results, newest
          [targets '()]       ; what may be probed: windows, surfaces' names
          [targets-for #f] [targets-at -1]
          [probe-items #f]    ; the Probe's toolbar's items
          [probe-view #f] [probe-view-for #f]   ; what the probe shown says
          [library #f]        ; Lines' library chosen: a name
          [line-chosen #f]    ; and its line chosen
          [libraries '()]     ; the libraries from files: ((name . file) ...)
          [libraries-at -1000000] ; when they were found (ms)
          [library-rows '()] [library-rows-for #f]   ; #(l name-text)
          [library-row #f]    ; the row of library
          [counts (make-hashtable equal-hash equal?)] ; name -> (ms . counts)
          [most-texts (make-weak-eq-hashtable)] ; counts -> its most, in words
          [lines-items #f]    ; Lines' toolbar's items
          [lines-view #f] [lines-view-for #f]   ; the counts shown, made up
          [where-owner #f]    ; the library of Where's procedure
          [owner-text #f] [owner-text-for #f] [owner-text-counted? #f]
          [source #f] [source-for #f]           ; Where's source, made up
          ;; the labels of the flame's and the treemap's boxes, which they
          ;; ask for at each draw, made once for each node
          [node-labels (make-weak-eq-hashtable)]
          [switching #f]      ; a library being switched: (name . on?)
          [ours? #f])         ; whether this window turned the tap on
      ;; the newest tick shown
      (define (newest-tick) (or held (profile-newest-tick)))
      ;; A number of tick seq's row in the Flow: a band's bytes, then its
      ;; strips' words.
      (define (flow-word seq j)
        (cond
          [(< j 4)
           (unless (eqv? band-seq seq)
             (allocations-tick-bands! band-row seq)
             (set! band-seq seq))
           (min allocations-bar-most (vector-ref band-row j))]
          [(= j 4)
           (let ([m (hashtable-ref marks seq #f)])
             (if m (allocations-pause-level (car m)) 0))]
          [(= j 5)
           (let ([m (hashtable-ref marks seq #f)])
             (if (and m (> (cdr m) 0)) 1 0))]
          [else (if (profile-tick-late? seq flow-period) 1 0)]))
      ;; What subject allocated in tick seq, bytes, computed once.
      (define (share-of seq subject)
        (unless (equal? subject share-subject)
          (do ([i 0 (fx+ i 1)]) ((fx= i (fxvector-length share-seqs)))
            (fxvector-set! share-seqs i -1))
          (set! share-subject subject))
        (let ([i (fxmodulo seq (fxvector-length share-seqs))])
          (if (fx= (fxvector-ref share-seqs i) seq)
              (fxvector-ref share-bytes i)
              (let ([n (if (profile-tick-kept? seq)
                           (profile-tick-subject-bytes seq subject)
                           0)])
                (fxvector-set! share-seqs i seq)
                (fxvector-set! share-bytes i n)
                n))))
      ;; Makes Who's rows anew: the subjects of the last two seconds'
      ;; ticks, or of the tick held, the heaviest first, each with its
      ;; cells' texts.
      (define (who-renew!)
        (let* ([newest (newest-tick)]
               [ticks (if held
                          (allocations-ticks held 1)
                          (allocations-ticks newest 120))])
          (set! who-ticks (max 1 (length ticks)))
          (set! who-span
            (max 1 (apply + (map (lambda (seq) (profile-tick-ref seq 'ms))
                                 ticks))))
          (set! who-all
            (max 1 (apply + (map (lambda (seq)
                                   (profile-tick-ref seq 'allocated))
                                 ticks))))
          (set! who
            (map (lambda (t)
                   (let ([bytes (cadr t)])
                     (vector (car t) bytes (caddr t)
                             (profile-subject-label (car t))
                             (format "~,1f" (/ (* bytes 1000.0) 1024
                                               who-span))
                             (format "~,1f" (/ bytes 1024.0 who-ticks))
                             (format "~,1f%" (/ (* 100.0 bytes) who-all))
                             (number->string (caddr t)))))
                 (sort (lambda (a b) (> (cadr a) (cadr b)))
                       (filter (lambda (t) (profile-subject? (car t)))
                               (profile-ticks-subjects ticks)))))
          (who-choose! selected)
          (when (eq? tab 'where)
            (set! paths (allocations-trim (allocation-paths)))
            (set! places
              (let ([all (allocation-places)])
                (map allocations-place-row
                     (list-head all (min 200 (length all))))))
            (place-choose! place))
          (set! last-tick newest)
          (set! last (now-ms))))
      ;; Chooses Who's row of subject (#f for none).
      (define (who-choose! subject)
        (set! selected subject)
        (set! who-row (and subject
                           (find (lambda (row)
                                   (equal? (vector-ref row 0) subject))
                                 who))))
      ;; Chooses Where's procedure (name file line), #f for none.
      (define (place-choose! it)
        (set! place it)
        (set! place-row
          (and it
               (find (lambda (row)
                       (and (equal? (vector-ref row 0) (car it))
                            (equal? (vector-ref row 1) (cadr it))
                            (eqv? (vector-ref row 2) (caddr it))))
                     places))))
      ;; Whether Who's numbers are due again: twice a second, or after 30
      ;; ticks, whichever comes first, and at once when a hold changes.
      (define (who-due?)
        (let ([newest (newest-tick)])
          (and newest
               (or (not last-tick)
                   (= last 0)
                   (and (not (eqv? newest last-tick))
                        (or (> (- (now-ms) last) 500)
                            (>= (abs (- newest last-tick)) 30)))))))
      ;; The libraries that come from files, found again every 5 s.
      (define (libraries-now)
        (when (> (- (now-ms) libraries-at) 5000)
          (set! libraries (allocation-libraries))
          (set! libraries-at (now-ms)))
        libraries)
      ;; The file of library name, or #f.
      (define (library-file name)
        (let ([l (assoc name (libraries-now))]) (and l (cdr l))))
      ;; The library whose file is file, or #f.
      (define (file-library file)
        (let find ([ls (libraries-now)])
          (cond [(null? ls) #f]
                [(string=? (cdar ls) file) (caar ls)]
                [else (find (cdr ls))])))
      ;; The lines of file, read once.
      (define (file-lines file)
        (or (hashtable-ref files file #f)
            (let ([v (allocations-file-lines file)])
              (hashtable-set! files file v)
              v)))
      ;; How often each line of a counted library ran, a tick
      ;; (allocation-line-counts), made again at most once a second; or #f.
      (define (line-counts name)
        (let ([c (hashtable-ref counts name #f)])
          (if (and c (< (- (now-ms) (car c)) 1000))
              (cdr c)
              (let ([new (allocation-line-counts name)])
                (hashtable-set! counts name (cons (now-ms) new))
                new))))
      ;; Whether library name is counted, and whether a switch of it is
      ;; under way, which ends once the service has made it so.
      (define (counted? name) (and (member name (allocation-counted-libraries))
                                   #t))
      (define (switching? name)
        (when (and switching
                   (eq? (counted? (car switching)) (cdr switching)))
          (set! switching #f))
        (and switching (equal? (car switching) name)))
      ;; Switches library name's counting on or off.
      (define (count-switch! name)
        (let ([on? (counted? name)])
          (set! switching (cons name (not on?)))
          (allocation-count-library! name (not on?))))
      (define (where-count!) (count-switch! where-owner))
      (define (lines-count!) (count-switch! library))
      ;; A button that switches library name's counting on or off, by
      ;; switch!.
      (define (count-button id name switch! x y w h)
        (let ([on? (and name (counted? name))])
          (ui-button ui id x y w h (if on? "Stop counting" "Count its lines")
                     switch!
                     'disabled (or (not name) (switching? name))
                     'tip (if on?
                              "Evaluate it again plain, as a reload does"
                              "Evaluate it again, as a reload does, with \
                               code that counts how often each of its \
                               lines runs: some 80 ms for the taskbar, 2 s \
                               for the ui kit, which most of the world \
                               imports"))))
      ;; The toolbar: the views, Record and Hold.
      (define (toolbar w)
        (let-values ([(tw th) (ui-tabs-size allocations-tab-labels)]
                     [(kw kh) (ui-checkbox-size "Record")]
                     [(bw bh) (ui-button-size "Resume" #f)])
          (unless bar-items
            (set! bar-items (list (list tw th draw-tabs)
                                  (list kw kh draw-record)
                                  (list bw bh draw-hold))))
          (allocations-size! (car bar-items) tw th)
          (allocations-size! (cadr bar-items) kw kh)
          (allocations-size! (caddr bar-items) bw bh)
          (ui-toolbar 0 0 w bar-items)))
      (define (draw-tabs x y w h)
        (ui-tabs ui 'tab x y h allocations-tabs tab on-tab))
      (define (on-tab t) (set! tab t) (set! last 0))
      (define (draw-record x y w h)
        (ui-checkbox ui 'record x y w h "Record" (allocation-recording?)
                     on-record
                     'tip "Sample the stack as the world allocates, to tell \
                           which procedures do: (allocation-record! #t), \
                           then (allocation-report)"))
      (define (on-record on?)
        (set! ours? on?)
        (allocation-record! on?))
      (define (draw-hold x y w h)
        (ui-button ui 'hold x y w h (if held "Resume" "Hold") on-hold
                   'disabled (not (profile-newest-tick))
                   'tip hold-tip))
      (define (on-hold)
        (set! held (and (not held) (profile-newest-tick)))
        (set! last 0))
      (define (hold-tip item)
        (if held
            (format "Held at tick ~a; the profiler goes on" held)
            "Hold the picture where it is; the profiler goes on"))
      ;; Who allocates: a row a subject, with what it allocated a second
      ;; and a tick, its share of all that was allocated, and its calls.
      (define who-columns
        (allocations-by-width
         (lambda (w)
           `((who "Who" ,(* w 0.40))
             (rate "KB/s" ,(* w 0.15) right
                   "What it allocated a second, over the last two seconds")
             (tick "KB/tick" ,(* w 0.15) right "What it allocated a tick")
             (share "Share" ,(* w 0.15) right
                    "Its part of all that was allocated then")
             (calls "Calls" ,(* w 0.15) right)))))
      (define (draw-who x y w h)
        (ui-table ui 'who x y w h (who-columns (ui-table-room w)) who who-row
                  on-who who-cell 'tip who-tip))
      (define (on-who row)
        (who-choose! (and (not (equal? (vector-ref row 0) selected))
                          (vector-ref row 0))))
      (define (who-cell row key cx cy cw ch flags)
        (ui-draw-cell cx cy cw ch flags
                      (vector-ref row (case key
                                        [(who) 3]
                                        [(rate) 4]
                                        [(tick) 5]
                                        [(share) 6]
                                        [else 7]))))
      (define (who-tip row)
        (format "~a: ~a in ~a ms~a" (vector-ref row 3)
                (allocations-bytes-text (vector-ref row 1))
                (exact (round who-span))
                (if (equal? (vector-ref row 0) selected)
                    "; its share is drawn over the Flow's bars"
                    "")))
      ;; Where the bytes are allocated: the tap's call paths as a flame
      ;; (a span, then the procedures from the outermost caller in); the
      ;; procedures by what their samples come down to; and the source of
      ;; the one chosen, its first line marked.
      (define places-columns
        (allocations-by-width
         (lambda (w)
           `((name "Procedure" ,(* w 0.32))
             (place "Source" ,(* w 0.26))
             (own "Own" ,(* w 0.14) right
                  "The bytes of the samples where it is the innermost \
                   procedure that has a source: the place in a \
                   program's own code that they come down to")
             (self "Self" ,(* w 0.14) right
                   "The bytes of the samples whose innermost procedure \
                    it is")
             (total "Total" ,(* w 0.14) right
                    "The bytes of the samples it is anywhere in")))))
      (define (draw-where x y w h)
        (let* ([all (max 1 (caddr paths))]
               [lines (and place (cadr place) (caddr place)
                           (file-lines (cadr place)))]
               [owner (and lines (file-library (cadr place)))]
               [head-h (if owner
                           (let-values ([(bw bh)
                                         (ui-button-size "Count its lines"
                                                         #f)])
                             (+ bh 4))
                           0)]
               [source-h (if lines
                             (+ head-h (* 10 (font-line-height 'mono-small)))
                             0)]
               [flame-h (quotient (- h source-h) 2)]
               [table-h (- (- h flame-h source-h) 16)])
          (set! where-all all)
          (set! where-owner owner)
          (if (= (caddr paths) 0)
              (ui-draw-label x y w 0 '(hint wrap)
                             "No samples yet: the tap records while Record \
                              is checked, a sample every 64 KB or so.")
              (ui-flame ui 'flame x y w flame-h paths
                        flame-label caddr cddddr
                        'tip flame-tip 'on-pick flame-pick))
          (ui-table ui 'places x (+ y flame-h 8) w table-h
                    (places-columns (ui-table-room w)) places place-row
                    on-place place-cell 'tip place-tip)
          (when lines
            ;; from two lines above the procedure's first on; with its
            ;; library's switch over it, and each line's runs a tick
            ;; beside it while the library is counted
            (let ([sy (+ (+ y flame-h 8) table-h 8)]
                  [counts (and owner (line-counts owner))])
              (when owner
                (let-values ([(bw bh) (ui-button-size (if counts
                                                          "Stop counting"
                                                          "Count its lines")
                                                      #f)])
                  (count-button 'where-count owner where-count! x sy bw bh)
                  (unless (and (equal? owner-text-for owner)
                               (eq? owner-text-counted? (and counts #t)))
                    (set! owner-text-for owner)
                    (set! owner-text-counted? (and counts #t))
                    (set! owner-text
                      (format "~s~a" owner
                              (if counts
                                  ": beside each line, how often it ran a \
                                   tick"
                                  ""))))
                  (ui-draw-label (+ x bw 8) sy (- w bw 8) bh '(dim)
                                 owner-text)))
              (unless (and (eq? source-for place) (pair? source)
                           (eq? (car source) counts))
                (set! source-for place)
                (set! source (allocations-source lines (caddr place) counts)))
              (ui-source ui 'source x (+ sy head-h) w (- source-h head-h)
                         (cadr source)
                         'first (caddr source) 'marked (cadddr source)
                         'notes (car (cddddr source)))))))
      (define (flame-label node)
        (or (hashtable-ref node-labels node #f)
            (let ([label (allocations-node-label node)])
              (hashtable-set! node-labels node label)
              label)))
      (define (flame-tip node)
        (let ([what (car node)])
          (format "~a: ~a, ~,1f%~a"
                  (allocations-node-label node)
                  (allocations-bytes-text (caddr node))
                  (/ (* 100.0 (caddr node)) where-all)
                  (if (and (pair? what) (not (eq? (car what) 'span))
                           (cadr what))
                      (format " (~a)"
                              (allocations-place-text (cadr what)
                                                      (caddr what)))
                      ""))))
      (define (flame-pick node)
        (let ([what (car node)])
          (when (and (pair? what) (not (eq? (car what) 'span)))
            (place-choose! what))))
      (define (on-place row)
        (let ([it (list (vector-ref row 0) (vector-ref row 1)
                        (vector-ref row 2))])
          (place-choose! (and (not (equal? it place)) it))))
      (define (place-cell row key cx cy cw ch flags)
        (ui-draw-cell cx cy cw ch flags
                      (vector-ref row (case key
                                        [(name) 6]
                                        [(place) 7]
                                        [(own) 8]
                                        [(self) 9]
                                        [else 10]))))
      (define (place-tip row)
        (format "~a: ~a, ~,1f% of the bytes sampled" (vector-ref row 6)
                (allocations-bytes-text (vector-ref row 4))
                (/ (* 100.0 (vector-ref row 4)) where-all)))
      ;; What the log has of collection seq, read once.
      (define (collection seq)
        (or (hashtable-ref rows seq #f)
            (let ([c (allocation-collection seq)])
              (hashtable-set! rows seq c)
              c)))
      (define (collection-ref seq name)
        (let ([c (collection seq)])
          (and c (cdr (assq name c)))))
      ;; The texts of collection seq's cells, made once.
      (define (collection-texts seq)
        (or (hashtable-ref row-texts seq #f)
            (let ([v (allocations-collection-texts
                      seq (lambda (name) (collection-ref seq name))
                      (if (threaded?) (get-thread-id) 0))])
              (hashtable-set! row-texts seq v)
              v)))
      ;; The log of collections, the newest first, and under it the one
      ;; chosen, generation by generation.
      (define collections-columns
        (allocations-by-width
         (lambda (w)
           `((seq "#" ,(* w 0.08) right)
             (pass "Pass" ,(* w 0.10)
                   "young: generation 0 into 1; middle: 1 into 2; old: 3 \
                    into itself; settle: all into 4")
             (pause "Pause" ,(* w 0.11) right)
             (allocated "Allocated" ,(* w 0.13) right
                        "Since the collection before")
             (survived "Kept" ,(* w 0.12) right
                       "What the generations above the young one grew by")
             (rate "Kept %" ,(* w 0.09) right)
             (held "Held" ,(* w 0.12) right
                   "How long its request was held off, till a frame \
                    was out")
             (by "By" ,(* w 0.10)
                 "The thread that performed it; loose: another thread, \
                  while a span other than the collector's was open, \
                  whose bytes are then off by some KB")
             (span "Asked from" ,(* w 0.15))))))
      (define (draw-collections x y w h)
        (let* ([count (allocation-collection-count)]
               [line (font-line-height 'ui)]
               [th (- (- h line line) 8)])
          ;; the last 500 collections, the newest first: what fell off
          ;; the end is forgotten and what is new read, once
          (unless (= count rows-count)
            (let ([low (max 0 (- count 500))])
              (do ([s (max 0 (- rows-count 500)) (+ s 1)])
                  ((>= s (min low rows-count)))
                (hashtable-delete! rows s)
                (hashtable-delete! row-texts s))
              (do ([s (max low rows-count) (+ s 1)]) ((>= s count))
                (when (collection s) (set! seqs (cons s seqs))))
              (set! seqs (allocations-cut! seqs low))
              (set! rows-count count)))
          (ui-table ui 'collections x y w th
                    (collections-columns (ui-table-room w)) seqs opened
                    on-collection collection-cell 'tip collection-tip)
          (when (and opened (collection opened))
            (unless (eqv? opened-for opened)
              (set! opened-for opened)
              (set! opened-text
                (let ([before (collection-ref opened 'before)]
                      [after (collection-ref opened 'after)])
                  (apply string-append
                         (format "#~a, by generation: " opened)
                         (map (lambda (g b a)
                                (format "~a: ~a to ~a~a" g
                                        (allocations-bytes-text b)
                                        (allocations-bytes-text a)
                                        (if (= g 4) "" "; ")))
                              '(0 1 2 3 4) before after)))))
            (ui-draw-label x (+ y th 8) w line '(dim) opened-text))))
      (define (on-collection seq)
        (set! opened (and (not (eqv? seq opened)) seq)))
      (define (collection-cell seq key cx cy cw ch flags)
        (ui-draw-cell cx cy cw ch flags
                      (vector-ref (collection-texts seq)
                                  (case key
                                    [(seq) 0]
                                    [(pass) 1]
                                    [(pause) 2]
                                    [(allocated) 3]
                                    [(survived) 4]
                                    [(rate) 5]
                                    [(held) 6]
                                    [(by) 7]
                                    [else 8]))))
      (define (collection-tip seq)
        (format "#~a: ~a, ~a kept of ~a" seq (collection-ref seq 'pass)
                (allocations-bytes-text (collection-ref seq 'survived))
                (let ([n (collection-ref seq 'allocated)])
                  (if n (allocations-bytes-text n) "–"))))
      ;; The heap as the last census found it: by owner (the code and
      ;; names, each layer's libraries and their states, the windows, the
      ;; processes) or by kind, as a treemap and as a table, with what
      ;; grew since the mark.
      (define (heap-renew!)
        (set! census (allocation-census))
        (set! grown (allocation-census-grown))
        (set! heap-row #f)
        (set! heap-chosen #f)
        (set! heap-all (if census (max 1 (cdr (assq 'bytes census))) 1))
        (set! kind-tree (and census (allocations-kind-tree census)))
        (heap-texts!))
      ;; Makes the rows of Heap's tables anew, with what grew since the
      ;; mark.
      (define (heap-texts!)
        (set! census-text-for #f)
        (set! heap-chosen #f)
        (let ([since (lambda (kind what)
                       (and grown
                            (let ([x (assoc what (cdr (assq kind grown)))])
                              (and x (cdr x)))))])
          (set! leaves
            (if census
                (map (lambda (l)
                       (let ([path (car l)] [node (cdr l)]
                             [since (since 'owners (car l))])
                         (vector l (car node)
                                 (let ([p (cdr (reverse path))])
                                   (if (or (null? p) (null? (cdr p)))
                                       ""
                                       (car p)))
                                 (allocations-bytes-text (cadr node))
                                 (format "~,1f%" (/ (* 100.0 (cadr node))
                                                    heap-all))
                                 (allocations-change-text since)
                                 (if since
                                     (format ", ~a since the mark"
                                             (allocations-change-text since))
                                     ""))))
                     (allocations-owner-leaves (cdr (assq 'owners census))))
                '()))
          (set! kinds
            (if census
                (map (lambda (k)
                       (let ([since (since 'kinds (car k))])
                         (vector k (format "~a" (car k))
                                 (number->string (cadr k))
                                 (allocations-bytes-text (caddr k))
                                 (format "~,1f%" (/ (* 100.0 (caddr k))
                                                    heap-all))
                                 (allocations-change-text since)
                                 (if since
                                     (format ", ~a since the mark"
                                             (allocations-change-text since))
                                     ""))))
                     (cdr (assq 'kinds census)))
                '())))
        (set! heap-chosen
          (and heap-row
               (find (lambda (row)
                       (eq? heap-row (if (eq? by 'owner)
                                         (cdr (vector-ref row 0))
                                         (car (vector-ref row 0)))))
                     (if (eq? by 'owner) leaves kinds)))))
      (define owners-columns
        (allocations-by-width
         (lambda (w)
           `((owner "Owner" ,(* w 0.34))
             (in "In" ,(* w 0.26)
                 "The library whose state it is, or windows, or processes")
             (bytes "Bytes" ,(* w 0.14) right "What it alone reaches")
             (share "Share" ,(* w 0.12) right)
             (since "Since mark" ,(* w 0.14) right)))))
      (define kinds-columns
        (allocations-by-width
         (lambda (w)
           `((kind "Kind" ,(* w 0.36))
             (count "Count" ,(* w 0.16) right)
             (bytes "Bytes" ,(* w 0.16) right)
             (share "Share" ,(* w 0.14) right)
             (since "Since mark" ,(* w 0.18) right)))))
      (define (draw-heap x y w h)
        (unless (eq? census (allocation-census)) (heap-renew!))
        (let-values ([(cw ch) (ui-button-size "Take a census" #f)]
                     [(mw mh) (ui-button-size "Mark" #f)]
                     [(tw th) (ui-tabs-size allocations-heap-labels)])
          (unless heap-items
            (set! heap-items (list (list cw ch draw-census)
                                   (list mw mh draw-mark)
                                   (list tw th draw-by))))
          (allocations-size! (car heap-items) cw ch)
          (allocations-size! (cadr heap-items) mw mh)
          (allocations-size! (caddr heap-items) tw th)
          (let* ([bar (ui-toolbar x y w heap-items)]
                 [line (font-line-height 'ui)]
                 [top (+ y bar 4)])
            (if (not census)
                (ui-draw-label x top w 0 '(hint wrap)
                               "No census yet: Take a census counts the \
                                live heap by owner (the code, each \
                                library's states, each window and process) \
                                and by kind.")
                (let* ([map-h (quotient (* 11 (- (- h bar line) 12)) 20)]
                       [table-y (+ (+ top line 4) map-h 8)]
                       [table-h (- (+ y h) table-y)])
                  (let ([second (allocations-second)])
                    (unless (eqv? census-text-for second)
                      (set! census-text-for second)
                      (set! census-text (allocations-census-text census
                                                                 grown))))
                  (ui-draw-label x top w line '(dim) census-text)
                  (ui-treemap ui (if (eq? by 'owner) '(heap owner) '(heap kind))
                              x (+ top line 4) w map-h
                              (if (eq? by 'owner)
                                  (cdr (assq 'owners census))
                                  kind-tree)
                              heap-node-label cadr cddr
                              'key car
                              'selected (and (pair? heap-row) heap-row)
                              'tip heap-node-tip)
                  (if (eq? by 'owner)
                      (ui-table ui 'owners x table-y w table-h
                                (owners-columns (ui-table-room w)) leaves
                                heap-chosen on-heap-row owner-cell
                                'tip owner-tip)
                      (ui-table ui 'kinds x table-y w table-h
                                (kinds-columns (ui-table-room w)) kinds
                                heap-chosen on-heap-row kind-cell
                                'tip kind-tip)))))))
      (define (draw-census x y w h)
        (ui-button ui 'census x y w h "Take a census"
                   allocation-census!
                   'tip "A full collection that counts the live heap by \
                         kind and by owner: the world stops for it, some \
                         100 ms. (allocation-census!) at a REPL"))
      (define (draw-mark x y w h)
        (ui-button ui 'mark x y w h "Mark" on-mark
                   'disabled (not census)
                   'tip "Keep this census, so that the next one shows what \
                         grew since"))
      (define (on-mark)
        (allocation-census-mark!)
        (set! grown #f)
        (heap-texts!))
      (define (draw-by x y w h)
        (ui-tabs ui 'by x y h allocations-heap-tabs by on-by))
      (define (on-by b)
        (set! by b)
        (set! heap-row #f)
        (set! heap-chosen #f))
      (define (heap-node-label node)
        (or (hashtable-ref node-labels node #f)
            (let ([label (format "~a  ~a" (car node)
                                 (allocations-bytes-text (cadr node)))])
              (hashtable-set! node-labels node label)
              label)))
      (define (heap-node-tip node)
        (format "~a: ~a, ~,1f% of the heap" (car node)
                (allocations-bytes-text (cadr node))
                (/ (* 100.0 (cadr node)) heap-all)))
      ;; A press on a row chooses its node (by owner) or kind, and a press
      ;; on the row chosen puts it away.
      (define (on-heap-row row)
        (let ([it (if (eq? by 'owner)
                      (cdr (vector-ref row 0))
                      (car (vector-ref row 0)))])
          (set! heap-row (and (not (eq? it heap-row)) it))
          (set! heap-chosen (and heap-row row))))
      (define (owner-cell row key cx cy cw ch flags)
        (ui-draw-cell cx cy cw ch flags
                      (vector-ref row (case key
                                        [(owner) 1]
                                        [(in) 2]
                                        [(bytes) 3]
                                        [(share) 4]
                                        [else 5]))))
      (define (owner-tip row)
        (let ([node (cdr (vector-ref row 0))])
          (format "~a: ~a~a" (car node) (allocations-bytes-text (cadr node))
                  (vector-ref row 6))))
      (define (kind-cell row key cx cy cw ch flags)
        (ui-draw-cell cx cy cw ch flags
                      (vector-ref row (case key
                                        [(kind) 1]
                                        [(count) 2]
                                        [(bytes) 3]
                                        [(share) 4]
                                        [else 5]))))
      (define (kind-tip row)
        (let ([k (vector-ref row 0)])
          (format "~a: ~a objects, ~a~a" (car k) (cadr k)
                  (allocations-bytes-text (caddr k)) (vector-ref row 6))))
      ;; Makes Hours' rows anew: each field's value now, its slope over
      ;; the last hour and over all the rows kept, its line, and their
      ;; texts.
      (define (hours-renew!)
        (set! hours-seen (allocation-hours-count))
        (set! hours-text-for #f)
        (set! hours
          (map (lambda (row)
                 (let* ([values (allocation-hours (car row))]
                        [now (if (null? values) 0 (car (reverse values)))]
                        [bytes? (eq? (caddr row) 'bytes)]
                        [per-day (lambda (n)
                                   (if n
                                       (string-append
                                        (allocations-change-text
                                         (exact (round n)))
                                        " a day")
                                       "–"))])
                   (vector row
                           (if bytes?
                               (allocations-bytes-text now)
                               (profile-ns-label now))
                           (if bytes?
                               (per-day (allocation-hours-slope (car row) 60))
                               "–")
                           (if bytes?
                               (per-day (allocation-hours-slope (car row)))
                               "–")
                           (allocations-thin values 240))))
               allocations-hours-rows)))
      (define hours-columns
        (allocations-by-width
         (lambda (w)
           `((what "What" ,(* w 0.20))
             (now "Now" ,(* w 0.13) right)
             (hour "Last hour" ,(* w 0.17) right
                   "How fast it grew over the last hour, a day")
             (day "Two days" ,(* w 0.17) right
                  "How fast it grew over the rows kept, a day")
             (line "Over the rows kept" ,(* w 0.33))))))
      ;; What the heap held a minute at a time over the last two days: each
      ;; generation, what Chez and the process hold, the GPU's bytes and
      ;; the longest pause, with how fast each grew.
      (define (draw-hours x y w h)
        (unless (= hours-seen (allocation-hours-count)) (hours-renew!))
        (let ([count (allocation-hours-count)]
              [line (font-line-height 'ui)]
              [second (allocations-second)])
          (unless (eqv? hours-text-for second)
            (set! hours-text-for second)
            (set! hours-text
              (if (< count 2)
                  "A row a minute; how fast each grows shows from the second \
                   row on."
                  (format "~a rows, a minute apart, the newest ~a"
                          (min count 2880)
                          (allocations-ago
                           (car (reverse (allocation-hours 'at))))))))
          (ui-draw-label x y w line '(dim) hours-text)
          (ui-table ui 'hours x (+ y line 8) w (- h line 8)
                    (hours-columns (ui-table-room w)) hours #f on-hours-row
                    hours-cell
                    'tip hours-tip)))
      (define (on-hours-row row) (void))
      (define (hours-cell row key cx cy cw ch flags)
        (if (eq? key 'line)
            (ui-draw-sparkline (+ cx 4) (+ cy 3) (- cw 8) (- ch 6) flags
                               (vector-ref row 4))
            (ui-draw-cell cx cy cw ch flags
                          (case key
                            [(what) (cadr (vector-ref row 0))]
                            [(now) (vector-ref row 1)]
                            [(hour) (vector-ref row 2)]
                            [else (vector-ref row 3)]))))
      (define (hours-tip row)
        (format "~a: ~a" (cadr (vector-ref row 0)) (vector-ref row 1)))
      ;; What a probe's results are kept by: a window's id, or a surface's
      ;; name.
      (define (probe-key what)
        (if (window? what)
            (cons 'window (window-id what))
            (cons 'surface what)))
      (define (probe-results what)
        (hashtable-ref probes (probe-key what) '()))
      (define (probe-least r) (let ([l (assq 'least r)]) (and l (cdr l))))
      ;; The Probe: a window's or a surface's draw run 20 times for the
      ;; least it allocates, against the probe before; the lines of the
      ;; counted libraries that ran in it; and the text of a check that
      ;; holds the draw to what it allocates now.
      (define probe-columns
        (allocations-by-width
         (lambda (w)
           `((what "What" ,(* w 0.40))
             (kind "Kind" ,(* w 0.20))
             (least "Least" ,(* w 0.20) right
                    "What its draw allocated at least, at the last probe")
             (change "Change" ,(* w 0.20) right
                     "Since the probe before")))))
      (define (draw-probe x y w h)
        ;; what may be probed, found again when a window comes or goes, or
        ;; once a second for the surfaces
        (let ([second (allocations-second)])
          (unless (and (eq? targets-for *windows*) (eqv? targets-at second))
            (set! targets-for *windows*)
            (set! targets-at second)
            (let ([new (append *windows* (surfaces))])
              (unless (equal? new targets) (set! targets new)))))
        (unless (member probe-what targets) (set! probe-what #f))
        (let* ([left-w (quotient (* 2 w) 5)]
               [rx (+ x left-w 8)] [rw (- w left-w 8)]
               [results (if probe-what (probe-results probe-what) '())])
          (ui-table ui 'probe-targets x y left-w h
                    (probe-columns (ui-table-room left-w)) targets probe-what
                    on-target target-cell 'tip target-tip)
          (let-values ([(pw ph) (ui-button-size "Probe 20 times" #f)]
                       [(cw ch) (ui-button-size "Copy the check" #f)])
            (unless probe-items
              (set! probe-items (list (list pw ph draw-probe-button)
                                      (list cw ch draw-copy-button))))
            (allocations-size! (car probe-items) pw ph)
            (allocations-size! (cadr probe-items) cw ch)
            (let ([bar (ui-toolbar rx y rw probe-items)])
              (unless (and (pair? probe-view-for)
                           (eq? (car probe-view-for) probe-what)
                           (eq? (cdr probe-view-for) results))
                (set! probe-view-for (cons probe-what results))
                (set! probe-view (allocations-probe-view probe-what results
                                                         library-file
                                                         file-lines)))
              (let* ([lh (font-line-height 'mono-small)]
                     [ty (ui-draw-label rx (+ y bar 4) rw 0
                                        (vector-ref probe-view 0)
                                        (vector-ref probe-view 1))]
                     [check-lines (vector-ref probe-view 2)]
                     [check-h (if (pair? check-lines)
                                  (+ 12 (* lh (length check-lines)))
                                  0)]
                     [ly (+ (+ ty 4 check-h) 8)])
                (when (pair? check-lines)
                  (ui-source ui 'check rx (+ ty 4) rw check-h check-lines))
                (cond
                  [(pair? (vector-ref probe-view 3))
                   (ui-source ui 'probe-lines rx ly rw (- (+ y h) ly)
                              (vector-ref probe-view 3)
                              'notes (vector-ref probe-view 4))]
                  [(pair? results)
                   (ui-draw-label
                    rx ly rw 0 '(hint wrap)
                    "Count a library's lines (in Lines) to see here which \
                     of them ran in a draw, and how often.")]))))))
      (define (on-target what)
        (set! probe-what (and (not (eq? what probe-what)) what)))
      (define (target-cell what key cx cy cw ch flags)
        (let* ([rs (probe-results what)]
               [a (and (pair? rs) (probe-least (car rs)))]
               [b (and a (pair? (cdr rs)) (probe-least (cadr rs)))])
          (ui-draw-cell cx cy cw ch flags
                        (case key
                          [(what) (allocations-what-label what)]
                          [(kind) (if (window? what) "window" "surface")]
                          [(least) (if a (allocations-bytes-text a) "")]
                          [else (if b (allocations-change-text (- a b))
                                    "")]))))
      (define (target-tip what)
        (let* ([rs (probe-results what)]
               [a (and (pair? rs) (probe-least (car rs)))])
          (format "~a: ~a"
                  (allocations-capital (allocations-draw-name what))
                  (if a
                      (format "~a at least, at the last probe"
                              (allocations-bytes-text a))
                      "choose it, then Probe 20 times"))))
      (define (draw-probe-button x y w h)
        (ui-button ui 'probe x y w h "Probe 20 times" on-probe
                   'disabled (not probe-what)
                   'tip "Run its draw 20 times, after two that warm it up, \
                         into a list that nothing shows, and keep the least \
                         it allocates: (allocation-probe-draw what 20) at a \
                         REPL"))
      (define (on-probe)
        (let ([r (allocation-probe-draw probe-what 20)])
          (hashtable-update! probes (probe-key probe-what)
                             (lambda (rs)
                               (cons r (list-head rs (min 9 (length rs)))))
                             '())))
      (define (draw-copy-button x y w h)
        (let ([now (and probe-what (pair? (probe-results probe-what))
                        (car (probe-results probe-what)))])
          (ui-button ui 'copy x y w h "Copy the check" on-copy
                     'disabled (not (and now (probe-least now)))
                     'tip "Copy a check that its draw allocates no more \
                           than now, with a quarter to spare, for a test to \
                           keep")))
      (define (on-copy)
        (clipboard-set!
         (allocations-check-text probe-what
                                 (probe-least
                                  (car (probe-results probe-what))))))
      ;; Lines: the libraries that come from files, the counted ones first;
      ;; the lines of the one chosen, the most run first, each with its runs
      ;; a tick; and the source around the line chosen.
      (define libraries-columns
        (allocations-by-width
         (lambda (w)
           `((library "Library" ,(* w 0.58))
             (counted "Counted" ,(* w 0.21))
             (runs "Most" ,(* w 0.21) right
                   "The runs a tick of its line that ran most")))))
      (define lines-columns
        (allocations-by-width
         (lambda (w)
           `((line "Line" ,(* w 0.14) right)
             (runs "A tick" ,(* w 0.16) right "How often it ran a tick")
             (text "Source" ,(* w 0.70))))))
      (define (draw-lines x y w h)
        (let* ([all (libraries-now)]
               [counted (allocation-counted-libraries)]
               [left-w (quotient (* 2 w) 5)]
               [rx (+ x left-w 8)] [rw (- w left-w 8)]
               [counts (and library (line-counts library))])
          ;; the libraries, the counted ones first, made again when either
          ;; changes
          (unless (and (pair? library-rows-for)
                       (eq? (car library-rows-for) all)
                       (eq? (cdr library-rows-for) counted))
            (set! library-rows-for (cons all counted))
            (set! library-rows
              (map (lambda (l) (vector l (format "~s" (car l))))
                   (append (filter (lambda (l) (counted? (car l))) all)
                           (remp (lambda (l) (counted? (car l))) all))))
            (library-choose! library))
          (ui-table ui 'libraries x y left-w h
                    (libraries-columns (ui-table-room left-w)) library-rows
                    library-row on-library library-cell 'tip library-tip)
          (let-values ([(aw ah) (ui-button-size "Count its lines" #f)]
                       [(sw sh) (ui-button-size "Stop counting" #f)])
            (unless lines-items
              (set! lines-items (list (list 0 0 draw-count))))
            (allocations-size! (car lines-items) (max aw sw) (max ah sh))
            (let ([bar (ui-toolbar rx y rw lines-items)])
              (unless (and (pair? lines-view-for)
                           (equal? (car lines-view-for) library)
                           (eq? (cdr lines-view-for) counts)
                           (eq? (vector-ref lines-view 4)
                                (and library (switching? library)))
                           (eqv? (vector-ref lines-view 5) line-chosen))
                (set! lines-view-for (cons library counts))
                (set! lines-view
                  (allocations-lines-view library counts
                                          (and library (switching? library))
                                          line-chosen
                                          (let ([file (and library
                                                           (library-file
                                                            library))])
                                            (and file (file-lines file))))))
              (let ([ty (ui-draw-label rx (+ y bar 4) rw 0 '(hint wrap)
                                       (vector-ref lines-view 0))]
                    [ran (vector-ref lines-view 1)])
                (when counts
                  (let* ([source (vector-ref lines-view 3)]
                         [source-h (if source
                                       (* 12 (font-line-height 'mono-small))
                                       0)]
                         [table-h (- (- (+ y h) ty 8)
                                     (if (> source-h 0) (+ source-h 8) 0))])
                    (ui-table ui 'lines rx (+ ty 8) rw table-h
                              (lines-columns (ui-table-room rw)) ran
                              (vector-ref lines-view 2) on-line line-cell
                              'tip line-tip)
                    (when source
                      (ui-source ui 'lines-source rx (- (+ y h) source-h) rw
                                 source-h (car source)
                                 'first (cadr source)
                                 'marked (caddr source)
                                 'notes (cadddr source))))))))))
      ;; Chooses Lines' library (a name, #f for none).
      (define (library-choose! name)
        (set! library name)
        (set! library-row
          (and name
               (find (lambda (row) (equal? (car (vector-ref row 0)) name))
                     library-rows))))
      (define (on-library row)
        (let ([name (car (vector-ref row 0))])
          (library-choose! (and (not (equal? name library)) name))
          (set! line-chosen #f)))
      (define (library-cell row key cx cy cw ch flags)
        (let* ([name (car (vector-ref row 0))]
               [c (and (counted? name) (line-counts name))])
          (ui-draw-cell cx cy cw ch flags
                        (case key
                          [(library) (vector-ref row 1)]
                          [(counted) (if c "yes" "")]
                          [else (if c (most-text c) "")]))))
      ;; The runs a tick of the line that ran most, in words, made once for
      ;; each of the counts.
      (define (most-text c)
        (or (hashtable-ref most-texts c #f)
            (let ([text (allocations-runs-text
                         (fold-left (lambda (m l) (max m (cdr l))) 0
                                    (cdr (assq 'lines c)))
                         (cdr (assq 'ticks c)))])
              (hashtable-set! most-texts c text)
              text)))
      (define (library-tip row)
        (let ([l (vector-ref row 0)])
          (format "~s, from ~a~a" (car l) (cdr l)
                  (if (counted? (car l)) "; its lines are counted" ""))))
      (define (draw-count x y w h)
        (count-button 'count library lines-count! x y w h))
      (define (on-line row)
        (let ([l (vector-ref row 0)])
          (set! line-chosen (and (not (eqv? (car l) line-chosen)) (car l)))))
      (define (line-cell row key cx cy cw ch flags)
        (ui-draw-cell cx cy cw ch flags
                      (vector-ref row (case key
                                        [(line) 1]
                                        [(runs) 2]
                                        [else 3]))))
      (define (line-tip row)
        (let ([l (vector-ref row 0)])
          (format "line ~a: ~a runs in ~a ticks" (car l) (cdr l)
                  (vector-ref row 4))))
      ;; The Flow: a bar a tick, its bytes banded by who, the collections,
      ;; the requests held and the late ticks over it, and the chosen
      ;; row's share over its bars. A press holds the app at that tick.
      (define (draw-flow x y w h)
        (let ([newest (newest-tick)]
              [oldest (profile-oldest-tick)])
          (when selected
            (unless (equal? selected flow-keys-for)
              (set! flow-keys-for selected)
              (set! flow-keys
                (append allocations-draw-bands
                        (list (cons 'chart-share
                                    (profile-subject-label selected)))))))
          (let*-values ([(keys) (if selected flow-keys allocations-draw-bands)]
                        [(kw kh) (ui-legend-size keys)]
                        [(gh) (- h kh 4)])
            (when newest
              ;; the scale, by the last 240 ticks, found again at each tick
              (unless (eqv? newest flow-top-tick)
                (set! flow-top-tick newest)
                (set! flow-top
                  (let fill ([seq newest] [n 0])
                    (if (and (fx< n (fxvector-length flow-ns))
                             (profile-tick-kept? seq))
                        (begin
                          (fxvector-set! flow-ns n
                                         (min allocations-bar-most
                                              (profile-tick-ref seq
                                                                'allocated)))
                          (fill (- seq 1) (fx+ n 1)))
                        (allocations-top! flow-ns n)))))
              (unless (eqv? flow-top flow-rules-top)
                (set! flow-rules-top flow-top)
                (set! flow-rules
                  (list (cons (quotient flow-top 2)
                              (allocations-bytes-text
                               (quotient flow-top 2))))))
              (unless (eqv? held flow-marked-for)
                (set! flow-marked-for held)
                (set! flow-marked (if held (list held) '())))
              (set! flow-period (pacer-period))
              (set! flow-newest newest)
              (set! cursor (allocations-place! marks cursor newest))
              (ui-stream-send! flow oldest newest flow-word)
              (ui-stream ui 'flow flow x y w gh newest oldest flow-top
                         flow-rules allocations-flow-stack 3
                         'tip flow-tip 'on-pick flow-pick
                         'doc '((L . "Hold here")) 'marked flow-marked
                         'over flow-over))
            (ui-draw-legend x (+ y gh 4) w kh '() keys))))
      (define (flow-tip seq)
        (and (profile-tick-kept? seq)
             (let ([m (hashtable-ref marks seq #f)])
               (format "tick ~a: ~a allocated~a" seq
                       (allocations-bytes-text
                        (profile-tick-ref seq 'allocated))
                       (if m
                           (format "; a collection of ~a"
                                   (profile-ns-label (car m)))
                           "")))))
      (define (flow-pick seq) (set! held seq) (set! last 0))
      ;; Draws the share of the subject chosen over the Flow's bars.
      (define (flow-over areas count)
        (when selected
          (let-values ([(px py pw ph) (apply values (cdr (assq 'bars areas)))])
            (do ([i 0 (+ i 1)]) ((= i count))
              (let-values ([(bx bw) (ui-bar-chart-bar areas count i)])
                (let* ([n (share-of (+ flow-newest (- i count -1)) selected)]
                       [high (div (* ph (min n flow-top)) flow-top)])
                  (when (and (>= bx px) (> high 0))
                    (fill-box bx (- (+ py ph) high)
                              (- bw (if (>= bw 3) 1 0)) high
                              'chart-share))))))))
      (define (draw win w h)
        (ui-begin! ui)
        (ui-draw-surface 0 0 w h '(page))
        (let* ([pad (ui-pad)]
               [y (+ (toolbar w) pad)]
               ;; whole pixels, so that the views' boxes need no flonum
               [column-w (flonum->fixnum
                          (flceiling (fl* 22.0 (font-char-width 'ui-small))))]
               [flow-h (max 96 (quotient (- h y) 3))]
               ;; sums of three at most, which Chez does in line: more go
               ;; through a list
               [view-w (- (- w pad pad) column-w pad)]
               [view-h (- (- h y flow-h) pad pad)])
          (cond
            ;; the census, the hours, the probe and the lines need no
            ;; profiler
            [(eq? tab 'heap) (draw-heap pad y view-w view-h)]
            [(eq? tab 'hours) (draw-hours pad y view-w view-h)]
            [(eq? tab 'probe) (draw-probe pad y view-w view-h)]
            [(eq? tab 'lines) (draw-lines pad y view-w view-h)]
            [(not (profile-on?))
             (ui-draw-label pad y view-w 0 '(hint wrap)
                            "Profiling is off: type (profile-on! #t) in a \
                             REPL, or check Profiling in Monitor, to see \
                             what allocates.")]
            [else
             (when (who-due?) (who-renew!))
             (case tab
               [(who) (draw-who pad y view-w view-h)]
               [(where) (draw-where pad y view-w view-h)]
               [else (draw-collections pad y view-w view-h)])])
          (allocations-draw-column (+ pad view-w pad) y column-w view-h
                                   column-sizes column-roots)
          (when (profile-on?)
            (draw-flow pad (+ y view-h pad) (- w pad pad) flow-h)))
        (ui-end! ui w h))
      (apply open-window "Allocations"
             'size (cons (max 720 (* 96 (font-char-width 'ui)))
                         (max 560 (* 22 (ui-table-row-height))))
             'min-size '(480 . 400)
             'draw (lambda (win w h) (draw win w h))
             'close (lambda (win)
                      (ui-stream-release! flow)
                      (when ours? (allocation-record! #f)))
             (append
              (ui-handlers ui)
              ;; while the window is seen, it is drawn again at each tick;
              ;; and the tap records from its opening, unless one records
              ;; already
              (list 'open (lambda (win)
                            (unless (allocation-recording?)
                              (set! ours? #t)
                              (allocation-record! #t))
                            (window-frame-soon! win))
                    'frame (lambda (win t)
                             (window-frame-soon! win)
                             (ui-frame ui win)
                             (unless held (invalidate! win)))))))))
