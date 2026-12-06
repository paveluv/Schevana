;;; (schevana core processes) — processes and the watchdog, built on Chez
;;; Scheme engines.
;;;
;;; The world runs on one thread, core1. Long computations become
;;; *processes*: engines that get a slice of fuel every frame, so an infinite
;;; loop in the REPL never freezes the world and can be killed with Ctrl+C. A
;;; process reloading the sources is no exception, but while it loads it
;;; holds the world still (*reloading*, (schevana core sources)): only it
;;; runs, and nothing draws.
;;;
;;; Every app handler (draw, key, frame, ...) also runs under a fuel budget
;;; via safe-call: if it loops forever or raises, only that window "crashes".
;;; System code reports its errors as notifications (report-error!).

(library (schevana core processes)
  (export
    core1-thread? core1-thread! in-engine? current-proc *profile-span*
    with-profile-span make-timeout-condition safe-call safe-call* safely
    safely-call guard-call guard-apply *dirty*
    request-frame! *frame-generation* request-redraw! *timers* after run-timers!
    *toasts* notify *last-error* report-error! proc proc? proc-id proc-name
    proc-state proc-ticks proc-started proc-wake *procs* *reloading* spawn procs
    find-proc kill! procs-ready? run-procs! sleep-ms proc-wait
    worklet-base-environment *worklet-environment* worklet? worklet
    worklet-spread define-worklet)
  (import (chezscheme)
          (only (schevana base) at-load condition->string define-hook
                define-made define-state forwarder-to library-layer)
          (only (schevana core platform) now-ms now-ns))

  (library-layer core)

  ;; Whether this thread is core1, the world's thread: the one that said so
  ;; (core1-thread!, as the world boots on it), or until then the one that
  ;; loaded this library. The world's state belongs to core1 alone, and SDL
  ;; to core0: a worker runs only worklets, in which neither can be named.
  (define-state *core1-thread-id* (get-thread-id))
  (define (core1-thread?) (fx= (get-thread-id) *core1-thread-id*))
  (define (core1-thread!) (set! *core1-thread-id* (get-thread-id)))

  ;; States, not plain definitions: a reload must not swap out parameters
  ;; that running engines are still parameterizing. Another thread's binding
  ;; is never core1's. in-engine? is true while untrusted code runs under a
  ;; watchdog: a process, in its engine, or a handler that safe-call times.
  ;; It is set at each handler's call, so on core1 it is a global, which
  ;; setting allocates nothing, and on other threads a thread parameter;
  ;; parameterize takes it as it takes a parameter.
  (define-state *in-engine* #f)
  (define-state in-engine?
    (let ([elsewhere (make-thread-parameter #f)])
      (case-lambda
        [() (if (core1-thread?) *in-engine* (elsewhere))]
        [(v) (if (core1-thread?) (set! *in-engine* v) (elsewhere v))])))
  (define-state current-proc (make-thread-parameter #f))

  ;; fuel per handler call: roughly 0.1s of pure Scheme
  (define handler-fuel 50000000)
  (define slice-fuel 10000)        ; per process slice; roughly 15us

  ;; The profiler's hook: #f, or (begin . end), procedures that (schevana
  ;; services profile) sets while it is on. (begin key part) opens a span of
  ;; key (a symbol, or a window's or a process's id) and part (a window
  ;; handler's kind, or #f; #t for a process's turn). (end outer?) closes the
  ;; innermost open span, or with outer? true (at the step's end) the
  ;; outermost, along with any that a raise left open. Six places run their
  ;; work in with-profile-span: the step, safely, a window's handler
  ;; (window-call), the drawing of each window (record-windows!, under
  ;; record-world!), a process's turn (run-procs!) and the waits for the
  ;; screen (screen-events). While the profiler is off, each costs a
  ;; variable read and a branch; key and part are computed only while the
  ;; hook is set. Nothing is allocated either way, and nothing is kept across
  ;; the work (a value live across an engine's run costs Chez a copy of the
  ;; frame).
  (define-state *profile-span* #f)

  (define-syntax with-profile-span
    (lambda (x)
      (syntax-case x ()
        [(_ key part body ...)
         (with-syntax ([outer? (equal? (syntax->datum #'key) ''step)])
           #'(let ([span *profile-span*])
               (if span
                   (begin
                     ((car span) key part)
                     (call-with-values (lambda () body ...)
                       (case-lambda
                         [(v) (let ([s *profile-span*])
                                (when s ((cdr s) outer?)))
                              v]
                         [vs (let ([s *profile-span*])
                               (when s ((cdr s) outer?)))
                             (apply values vs)])))
                   (begin body ...))))])))

  (define (make-timeout-condition who)
    (condition (make-error) (make-who-condition who)
               (make-message-condition
                "exceeded its time budget (infinite loop?)")))

  ;; What the thread's timer raises when a call's fuel is spent.
  (define-made safe-call-timeout (make-timeout-condition 'safe-call))

  ;; The thread's timer, when a call's fuel is spent: raises the timeout,
  ;; and again soon after, until the call's own guard has it (a guard
  ;; within the call may take it first).
  (define (safe-call-timeout!)
    (set-timer 10000)
    (raise safe-call-timeout))

  ;; Calls thunk. If it raises or runs out of fuel, returns (on-error
  ;; condition). In a process, the engine's slices time thunk. Elsewhere
  ;; the thread's timer does, armed here with the fuel, as an engine
  ;; would, at no cost: nothing switches the call out, so in-engine? is
  ;; set and put back, not bound. A call within one under a watchdog is
  ;; timed by that one, and lets its timeout through.
  (define (safe-call who thunk on-error)
    (safe-call* who safe-call-error on-error thunk 0 #f #f #f #f #f))

  (define (safe-call-error c on-error who) (on-error c))

  ;; safe-call of (proc a ...), n arguments of the five, an error going to
  ;; (on-error condition arg who) (guard-call): what a handler's call is,
  ;; with nothing to make for it.
  (define (safe-call* who on-error arg proc n a0 a1 a2 a3 a4)
    (cond
      ;; a process, which its engine may switch out, or another thread
      [(or (current-proc) (not (core1-thread?)))
       (guard (c [(not (eq? c safe-call-timeout)) (on-error c arg who)])
         (guard-apply proc n a0 a1 a2 a3 a4))]
      [(in-engine?)
       (guard-call who on-error arg proc n a0 a1 a2 a3 a4 #t)]
      [else
       (in-engine? #t)
       ;; a thread parameter, which setting allocates: set only when an
       ;; engine has set its own
       (unless (eq? (timer-interrupt-handler) safe-call-timeout!)
         (timer-interrupt-handler safe-call-timeout!))
       (set-timer handler-fuel)
       (call-with-values
         (lambda () (guard-call who on-error arg proc n a0 a1 a2 a3 a4 #f))
         (case-lambda
           [(v) (set-timer 0) (in-engine? #f) v]
           [vs (set-timer 0) (in-engine? #f) (apply values vs)]))]))

  ;; For trusted system code: errors are reported, but there is no fuel limit.
  (define (safely who thunk) (safely-call who thunk 0 #f))

  ;; safely of (proc), or of (proc arg) when n is 1: a call with nothing to
  ;; make for it.
  (define (safely-call who proc n arg)
    (with-profile-span who #f
      (if (or (current-proc) (not (core1-thread?)))
          (guard (c [#t (report-error! who c)])
            (guard-apply proc n arg #f #f #f #f))
          (guard-call who safely-error #f proc n arg #f #f #f #f #f))))

  (define (safely-error c arg who) (report-error! who c))

  ;;; ------------------------------------------------------------------
  ;;; guards
  ;;; guard-call's guard allocates only its escape (a one-shot
  ;;; continuation) and its handler's place on the handler stack. A call's
  ;;; procedure and arguments, its escape and what to do with an error are
  ;;; kept in a row of a vector made once, a row for each depth of nested
  ;;; guards (64 at most), and each depth has a handler and a thunk of its
  ;;; own, made once too. Only core1 outside an engine guards so, since an
  ;;; engine switched out would leave its rows to be written over.

  (define guard-most 64)
  ;; a row: escape, who, on-error, arg, proc, n, a0 .. a4, through?
  (define guard-width 12)
  (define-made guard-rows (make-vector (* guard-most guard-width) #f))
  (define-state *guard-depth* 0)

  (define (guard-ref d i) (vector-ref guard-rows (fx+ (fx* d guard-width) i)))
  (define (guard-set! d i v)
    (vector-set! guard-rows (fx+ (fx* d guard-width) i) v))

  (define (guard-each make)
    (let ([v (make-vector guard-most)])
      (do ([d 0 (fx+ d 1)]) ((fx= d guard-most) v)
        (vector-set! v d (make d)))))
  (define-made guard-handlers
    (guard-each (lambda (d) (lambda (c) (guard-raised d c)))))
  (define-made guard-thunks
    (guard-each (lambda (d)
                  (lambda ()
                    (guard-apply (guard-ref d 4) (guard-ref d 5) (guard-ref d 6)
                                 (guard-ref d 7) (guard-ref d 8) (guard-ref d 9)
                                 (guard-ref d 10))))))

  (define (guard-apply proc n a0 a1 a2 a3 a4)
    (case n
      [(0) (proc)]
      [(1) (proc a0)]
      [(2) (proc a0 a1)]
      [(3) (proc a0 a1 a2)]
      [(4) (proc a0 a1 a2 a3)]
      [else (proc a0 a1 a2 a3 a4)]))

  ;; Calls (proc a ...), n of the five arguments, and returns what it
  ;; returns; if it raises, returns (on-error condition arg who). A timeout
  ;; of the watchdog goes through to the guard that armed it when
  ;; through? is true; at the one that did, on-error is given a timeout
  ;; condition of who's.
  (define (guard-call who on-error arg proc n a0 a1 a2 a3 a4 through?)
    (let ([d *guard-depth*])
      (if (fx= d guard-most)
          (errorf who "guards nest more than ~a deep" guard-most)
          (call/1cc
           (lambda (k)
             (guard-set! d 0 k)
             (guard-set! d 1 who)
             (guard-set! d 2 on-error)
             (guard-set! d 3 arg)
             (guard-set! d 4 proc)
             (guard-set! d 5 n)
             (guard-set! d 6 a0)
             (guard-set! d 7 a1)
             (guard-set! d 8 a2)
             (guard-set! d 9 a3)
             (guard-set! d 10 a4)
             (guard-set! d 11 through?)
             (set! *guard-depth* (fx+ d 1))
             (call-with-values
               (lambda ()
                 (with-exception-handler (vector-ref guard-handlers d)
                   (vector-ref guard-thunks d)))
               (case-lambda
                 [(v) (guard-close! d) v]
                 [vs (guard-close! d) (apply values vs)])))))))

  ;; Ends the guard at depth d, and lets go of what its row held.
  (define (guard-close! d)
    (set! *guard-depth* d)
    (do ([i 0 (fx+ i 1)]) ((fx= i guard-width))
      (guard-set! d i #f)))

  (define (guard-condition c who through?)
    (if (and (eq? c safe-call-timeout) (not through?))
        (make-timeout-condition who)
        c))

  ;; What the guard at depth d does with what its call raised: a timeout
  ;; it lets through goes on out; else on-error's value is the guard's. A
  ;; raise in on-error is reported.
  (define (guard-raised d c)
    (let ([through? (guard-ref d 11)])
      (if (and through? (eq? c safe-call-timeout))
          (raise-continuable c)
          (let ([k (guard-ref d 0)] [who (guard-ref d 1)]
                [on-error (guard-ref d 2)] [arg (guard-ref d 3)])
            (guard-close! d)
            (k (guard (e [#t (report-error! who e) #f])
                 (on-error (guard-condition c who through?) arg who)))))))

  ;;; ------------------------------------------------------------------
  ;;; asked of the loop
  ;;; A frame, and a call after a while: the loop ((schevana core loop))
  ;;; checks for both at each step.

  ;; whether the next tick draws a frame, #t or #f; request-frame! of a box
  ;; asks for one only when the box isn't empty
  (define-state *dirty* #t)

  (define request-frame!
    (case-lambda
      [() (set! *dirty* #t)]
      [(x y w h) (when (and (> w 0) (> h 0)) (set! *dirty* #t))]))

  ;; A frame with everything in it drawn again. Each call starts a new
  ;; generation, which whatever keeps a drawing compares its own with (a
  ;; window's lists, (schevana core windows)).
  (define-state *frame-generation* 0)

  (define (request-redraw!)
    (set! *frame-generation* (+ *frame-generation* 1))
    (request-frame!))

  (define-state *timers* '())     ; (#(due-ms thunk fueled?) ...) by due time

  ;; (after 1000 (lambda () (notify "a second later"))). The timer is linked
  ;; in place, after those due no later, so each costs a vector and a pair,
  ;; however many are set. One set in an engine (an app's handler, a
  ;; process, or one of their timers) runs in an engine too, with fuel; one
  ;; of the world's own runs as it is. Its due time is a whole ms, whatever
  ;; ms is, since the loop's wait is worked out from it in whole ns; one
  ;; that is never due (+inf.0 ms) is not kept.
  (define (after ms thunk)
    (let* ([due (+ (now-ms) ms)]
           [t (vector due thunk (in-engine?))]
           [cell (list t)])
      (unless (infinite? due)
        (let ([due (exact (ceiling due))])
          (vector-set! t 0 due)
          (if (or (null? *timers*) (< due (vector-ref (car *timers*) 0)))
              (begin (set-cdr! cell *timers*) (set! *timers* cell))
              (let ins ([ts *timers*])
                (if (or (null? (cdr ts)) (< due (vector-ref (cadr ts) 0)))
                    (begin (set-cdr! cell (cdr ts)) (set-cdr! ts cell))
                    (ins (cdr ts)))))))
      t))

  ;; Runs the timers that are due, in order. An error in one of the world's
  ;; own timers ends this turn's run (run-timers! runs under safely); those
  ;; still due run on the next turn.
  (define (run-timers!)
    (let loop ()
      (when (and (pair? *timers*) (<= (vector-ref (car *timers*) 0) (now-ms)))
        (let ([t (car *timers*)])
          (set! *timers* (cdr *timers*))
          (if (vector-ref t 2)
              (safe-call 'timer (vector-ref t 1)
                         (lambda (c) (report-error! 'timer c)))
              ((vector-ref t 1)))
          (loop)))))

  ;;; ------------------------------------------------------------------
  ;;; notifications
  ;;; The queue is the core's; how a toast looks is the desktop's.

  (define-state *toasts* '())   ; (#(expires-at text color) ...)

  (define (expire-toasts!)
    (let ([now (now-ms)])
      (when (exists (lambda (t) (< (vector-ref t 0) now)) *toasts*)
        (set! *toasts* (filter (lambda (t) (>= (vector-ref t 0) now)) *toasts*))
        (request-frame!))))

  (define notify
    (case-lambda
      [(msg) (notify msg 'accent)]
      [(msg color)
       (let ([text (list->string
                    (map (lambda (c) (if (char=? c #\newline) #\space c))
                         (string->list
                          (if (string? msg) msg (format "~a" msg)))))])
         (set! *toasts*
           (append *toasts* (list (vector (+ (now-ms) 5000) text color))))
         (when (> (length *toasts*) 5) (set! *toasts* (cdr *toasts*)))
         (request-frame!)
         (after 5001 (lambda () (expire-toasts!))))]))

  (define-state *last-error* (cons "" 0))

  ;; System-level errors become a red notification (and a line on stderr).
  (define (report-error! who c)
    (let ([msg (format "~a: ~a" who (condition->string c))])
      (unless (and (string=? msg (car *last-error*))
                   (< (- (now-ms) (cdr *last-error*)) 5000))
        (set! *last-error* (cons msg (now-ms)))
        (notify msg 'red)
        (fprintf (console-error-port) "schevana: ~a\n" msg))))

  ;;; ---------------------------------------------------------------- processes

  (define-record-type proc
    (nongenerative schevana-proc)
    (fields id name (mutable engine) (mutable state) on-done
            (mutable ticks) started (mutable wake)))

  (at-load
   (record-writer (record-type-descriptor proc)
     (lambda (p port wr)
       (fprintf port "#<proc ~a ~s ~a>" (proc-id p) (proc-name p)
                (proc-state p)))))

  (define-state *procs* '())
  (define-state *next-pid* 1)
  ;; (proc . file) while that process loads the sources ((schevana core
  ;; sources))
  (define-state *reloading* #f)

  ;; (spawn name thunk [on-done]) starts a process. on-done receives
  ;; (status value): 'ok and the list of results, 'error and a condition,
  ;; or 'killed and #f. Output goes wherever current-output-port pointed
  ;; when spawn was called (so processes started in a REPL print there).
  (define spawn
    (case-lambda
      [(name thunk) (spawn name thunk (lambda (status value) (void)))]
      [(name thunk on-done)
       (let* ([out (current-output-port)]
              [p (make-proc *next-pid* name #f 'running on-done 0 (now-ms) 0)])
         (set! *next-pid* (+ *next-pid* 1))
         (proc-engine-set! p
           (make-engine
            (lambda ()
              (parameterize ([in-engine? #t] [current-proc p]
                             [current-output-port out] [current-error-port out])
                (guard (c [#t (cons 'error c)])
                  (call-with-values thunk (lambda vals (cons 'ok vals))))))))
         (set! *procs* (append *procs* (list p)))
         p)]))

  (define (procs) *procs*)

  (define (find-proc p)
    (if (proc? p) p (find (lambda (q) (eqv? (proc-id q) p)) *procs*)))

  (define (proc-finish! p state value)
    (when (memq p *procs*)
      (set! *procs* (remq p *procs*))
      (proc-state-set! p state)
      (safe-call 'on-done (lambda () ((proc-on-done p) state value))
                 (lambda (c) (report-error! 'proc c)))
      (request-redraw!)))

  (define (kill! p)
    (let ([p (find-proc p)])
      (when p (proc-finish! p 'killed #f))))

  (define (run-slice! p)
    (when (memq p *procs*)
      ((proc-engine p) slice-fuel
       (lambda (left r) (proc-finish! p (car r) (cdr r)))
       (lambda (eng)
         (proc-engine-set! p eng)
         (proc-ticks-set! p (+ (proc-ticks p) slice-fuel))))))

  (define (proc-ready? p) (<= (proc-wake p) (now-ms)))

  ;; While one process reloads the sources, only it runs, since the others
  ;; might call half-loaded code.
  (define (proc-may-run? p)
    (and (proc-ready? p) (or (not *reloading*) (eq? p (car *reloading*)))))

  (define (procs-ready?) (exists proc-may-run? *procs*))

  ;; Runs ready processes round-robin until budget-ms has elapsed: in its
  ;; turn each one runs slices for its share of the time left, while it may
  ;; run.
  (define (run-procs! budget-ms)
    (let ([deadline (+ (now-ms) budget-ms)])
      (let loop ()
        (let ([ready (filter proc-may-run? *procs*)])
          (when (and (pair? ready) (< (now-ms) deadline))
            (for-each
             (lambda (p)
               ;; the clock is read once: a ms turning between two reads would
               ;; end a lone process's turn a ms short and give it a second
               ;; turn
               (let* ([now (now-ms)]
                      [until (+ now (/ (- deadline now) (length ready)))])
                 (with-profile-span (proc-id p) #t
                   (let turn ()
                     (when (and (memq p *procs*) (proc-may-run? p))
                       (run-slice! p)
                       (when (< (now-ms) until) (turn)))))))
             ready)
            (loop))))))

  ;; Gives up the CPU for ms milliseconds (only inside a process). A timer
  ;; ends the loop's wait for it, since a still world may wait with no end
  ;; (the second pacer's).
  (define (sleep-ms ms)
    (let ([p (current-proc)])
      (unless p
        (errorf 'sleep-ms "can only sleep inside a process (use spawn)"))
      (let ([until (+ (now-ms) ms)])
        (proc-wake-set! p until)
        (after ms void)
        (let loop ()
          (engine-block)
          (when (< (now-ms) until) (loop))))))

  ;; Inside a process, returns the values that something done elsewhere
  ;; hands to a then. (start done) begins that work, which calls (done v
  ;; ...) later on core1 (a read back from the GPU, a vat's job) or at once.
  ;; Meanwhile the process waits without being run, and core1 goes on, so a
  ;; REPL's input reads as if the call had returned the values. Outside a
  ;; process nothing may wait: it raises as who, and start is never called.
  (define (proc-wait who start)
    (let ([p (current-proc)] [got #f])
      (unless p
        (errorf who "only a process waits (spawn): here, hand a then what it \
                     gives"))
      (proc-wake-set! p (most-positive-fixnum))
      (start (lambda vals (set! got vals) (proc-wake-set! p 0)))
      (let loop () (unless got (engine-block) (loop)))
      (apply values got)))

  ;;; ---------------------------------------------------------------- worklets
  ;;; What a worker thread runs. A worklet is a procedure compiled in the
  ;;; worklet environment, where only this is in reach: Scheme's pure core
  ;;; (no I/O, no eval), fixnums, flonums, bitwise operations, bytevectors,
  ;;; fxvectors, flvectors, boxes, raising and catching (but not reading a
  ;;; condition), the clock (now-ns), the thread's id and the worklets
  ;;; defined so far. SDL and the world's state are out of reach: a worklet
  ;;; that names anything else is refused when it is defined, so all it
  ;;; touches is what it is handed. Of that, it can look inside plain data
  ;;; only (pairs, vectors, boxes and the like), never a record. The worklets
  ;;; are in the environment as forwarders to the world's own bindings, and
  ;;; the clock as a procedure that calls the world's. A worklet that sets
  ;;; any top-level name is refused, since that name would be state that
  ;;; worker threads write at once.
  ;;;
  ;;;   (define-worklet (step! grid next lo hi) ...)
  ;;;   (worklet (x) (fx* x x))                       one without a name

  (define (worklet-base-environment)
    (let ([e (copy-environment
              (environment '(rnrs base) '(rnrs control) '(rnrs lists)
                           '(rnrs arithmetic fixnums)
                           '(rnrs arithmetic flonums)
                           '(rnrs arithmetic bitwise) '(rnrs bytevectors)
                           '(rnrs exceptions)
                           '(only (chezscheme)
                                  fx= fx< fx> fx<= fx>= fx+ fx- fx* fx1+ fx1-
                                  fxquotient fxremainder fxmodulo fxabs fxmin
                                  fxmax fxzero? fxlogand fxlogor fxlogxor
                                  fxsll fxsrl fxsra
                                  fl= fl< fl> fl<= fl>= fl+ fl- fl* fl/
                                  fixnum->flonum flonum->fixnum
                                  add1 sub1 iota void
                                  box unbox set-box! box-cas!
                                  make-fxvector fxvector fxvector-length
                                  fxvector-ref fxvector-set!
                                  make-flvector flvector flvector-length
                                  flvector-ref flvector-set! flvector-fill!
                                  get-thread-id))
              #t)])
      ;; the clock, as a procedure of the worklets' own that calls now-ns,
      ;; so that a redefinition of now-ns takes effect; the core's binding
      ;; itself is nothing a worklet may name
      (define-top-level-value 'now-ns (lambda () (now-ns)) e)
      e))

  (define-state *worklet-environment* (worklet-base-environment))
  (define-state *worklets* (make-weak-eq-hashtable))   ; worklet: #t

  (define (worklet? x) (hashtable-contains? *worklets* x))

  ;; Returns what form refers to at the top level, as expand gives it: a
  ;; list of (ref . name) and (set . name).
  (define (worklet-free-names form env)
    (let walk ([x (expand form env)] [acc '()])
      (let ([op (and (pair? x) (pair? (car x)) (eq? (caar x) '$primitive)
                     (car (last-pair (car x))))])
        (cond
          [(not (pair? x)) acc]
          [(and (memq op '($top-level-value $set-top-level-value!))
                (pair? (cdr x)) (pair? (cadr x)) (eq? (caadr x) 'quote))
           (walk (cddr x)
                 (cons (cons (if (eq? op '$top-level-value) 'ref 'set)
                             (string->symbol (symbol->string (cadadr x))))
                       acc))]
          [else (walk (cdr x) (walk (car x) acc))]))))

  ;; Compiles form, a lambda, in env as the worklet who. Every name it uses
  ;; must be env's: env's own, or what env was given (the clock and the
  ;; worklets, as forwarders, which a reference names by the binding they
  ;; reach).
  (define (worklet-compile who form env)
    (let ([names (environment-symbols env)])
      (for-each (lambda (n)
                  (cond [(eq? (car n) 'set)
                         (errorf who "a worklet sets no top-level name: ~s"
                                 (cdr n))]
                        [(not (memq (cdr n) names))
                         (errorf who "~s is out of a worklet's reach"
                                 (cdr n))]))
                (worklet-free-names form env)))
    (let ([p (eval form env)])
      (hashtable-set! *worklets* p #t)
      p))

  (define-syntax worklet
    (syntax-rules ()
      [(_ formals body ...)
       (worklet-compile 'worklet '(lambda formals body ...)
                        *worklet-environment*)]))

  ;; (worklet-spread chunk start end worklet arg ...) calls (worklet lo hi
  ;; arg ...) over [start, end), in chunks of at least chunk. Once (schevana
  ;; services crew) sets it, the crew's threads share the chunks; until then
  ;; they run on this thread.
  (define-hook (worklet-spread chunk start end proc . args)
    (when (< start end) (apply proc start end args)))

  ;; (define-worklet (name . formals) body ...) defines a worklet where the
  ;; form is. The worklet environment gets a forwarder to it before it
  ;; compiles, so that it may call itself and the other worklets see it when
  ;; it is redefined.
  (define-syntax define-worklet
    (syntax-rules ()
      [(_ (name . formals) body ...)
       (begin
         (at-load (define-top-level-syntax 'name (forwarder-to #'name)
                                           *worklet-environment*))
         (define name (worklet-compile 'name '(lambda formals body ...)
                                       *worklet-environment*)))])))
