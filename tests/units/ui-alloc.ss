;;; tests/units/ui-alloc.ss — what the ui kit allocates as a window draws
;;; ((schevana kits ui)): a draw fills the regions of its ui's pool again
;;; and finds the ids of its widgets' pieces made, so that what a draw
;;; makes is the app's own, not the kit's. Each draw is measured as the
;;; Probe measures it (allocation-probe-draw): the least of several.

(for-each close-window! (windows))
(steps 2)

;; Opens a window whose draw begins its ui, calls (body ui w h) and ends it.
(define (ui-alloc-test-window title body)
  (let ([ui (make-ui)])
    (apply open-window title 'size '(300 . 200)
           'draw (lambda (win w h)
                   (ui-begin! ui)
                   (body ui w h)
                   (ui-end! ui w h))
           (ui-handlers ui))))

(define (ui-alloc-test-least win)
  (cdr (assq 'least (allocation-probe-draw win 10))))

(let* ([none (ui-alloc-test-window "None" (lambda (ui w h) #f))]
       [many (ui-alloc-test-window
              "Many"
              (lambda (ui w h)
                (do ([i 0 (+ i 1)]) ((= i 100))
                  (let ([id (ui-id ui 'piece 'row i)])
                    (ui-region!* ui id 0 i 10 1 #f #f #f #f #f '() #f)
                    (ui-flags* ui id '())))))]
       ;; a third window, opened last, has the focus, so that the two above
       ;; draw alike
       [other (ui-alloc-test-window "Other" (lambda (ui w h) #f))])
  (steps 2)
  (let ([a (ui-alloc-test-least none)] [b (ui-alloc-test-least many)])
    (for-each close-window! (list none many other))
    (steps 1)
    (check (format "a draw's regions are its ui's, filled again, and the ids \
                    of its pieces and their flags are found, not made: 100 \
                    regions allocate nothing past a draw with none (~a \
                    bytes, ~a)" b a)
           (<= b a))))

;; A scroll view whose content fits, one whose content goes on past it,
;; with its bar, and the same bar drawn alone.
(let* ([fits (ui-alloc-test-window
              "Fits"
              (lambda (ui w h) (ui-scroll ui 'v 0 0 w h (lambda (top) top))))]
       [tall (ui-alloc-test-window
              "Tall"
              (lambda (ui w h)
                (ui-scroll ui 'v 0 0 w h (lambda (top) (+ top 600)))))]
       [bar (ui-alloc-test-window
             "Bar"
             (lambda (ui w h)
               (let ([bw (ui-scrollbar-width)])
                 (ui-scrollbar ui 'b (- w bw) 0 bw h 0 600 h void))))]
       [none (ui-alloc-test-window "None" (lambda (ui w h) #f))]
       [other (ui-alloc-test-window "Other" (lambda (ui w h) #f))])
  (steps 2)
  (let ([base (ui-alloc-test-least none)]
        [f (ui-alloc-test-least fits)]
        [t (ui-alloc-test-least tall)]
        [b (ui-alloc-test-least bar)])
    (for-each close-window! (list fits tall bar none other))
    (steps 1)
    ;; the wheel's handler and the one the bar is given are closures of
    ;; three names each
    (check (format "a scroll view makes no list as it draws and cuts its \
                    regions: whose content fits, it allocates only its \
                    wheel's handler (~a bytes past a draw with none, ~a); \
                    with its bar, past that only what the bar drawn alone \
                    does and the handler it gives the bar (~a; the bar \
                    alone ~a)"
                   (- f base) base (- t f) (- b base))
           (and (<= (- f base) 32) (<= (- t f) (+ (- b base) 32))))))

;; Labels centered in odd gaps (a table's 31-pixel rows hold 18-pixel
;; lines), cells, a table's cells and its headings' tooltips, a legend, a
;; sparkline, a wrapped hint and a toolbar's walk, each against what draws
;; nothing of it.
(define ui-alloc-test-rows
  (map (lambda (i) (list (format "row ~a" i) (number->string (* 1000 i))))
       (iota 5)))

;; Returns a table's draw: its columns with tooltips or none, its cells
;; drawn or not.
(define (ui-alloc-test-table tips? cells?)
  (lambda (ui w h)
    (ui-table ui 't 0 0 w h
              (if tips?
                  '((name "Name" 150 "Its name") (n "N" 100 right "A number"))
                  '((name "Name" 150) (n "N" 100 right)))
              ui-alloc-test-rows #f (lambda (row) #f)
              (lambda (row key cx cy cw ch flags)
                (when cells?
                  (ui-draw-cell cx cy cw ch flags
                                (if (eq? key 'name) (car row) (cadr row))))))))

(define ui-alloc-test-items
  (map (lambda (i) (list 60 24 (lambda (x y w h) #f))) (iota 3)))

(let* ([labels (ui-alloc-test-window
                "Labels"
                (lambda (ui w h)
                  (do ([i 0 (+ i 1)]) ((= i 10))
                    (ui-draw-label 10 (* i 10) 201 21 '(center) "A label")
                    (ui-draw-label 10 (* i 10) 200 20 '(right dim) "A label")
                    (ui-draw-cell 0 (* i 10) 101 31 '(right) "1234"))))]
       [bare (ui-alloc-test-window "Bare" (ui-alloc-test-table #f #f))]
       [full (ui-alloc-test-window "Full" (ui-alloc-test-table #t #t))]
       [charts (ui-alloc-test-window
                "Charts"
                (lambda (ui w h)
                  (ui-draw-legend 0 0 w 20 '()
                                  '((chart-1 . "windows") (chart-3 . "procs")))
                  (ui-draw-sparkline 0 30 100 20 '() '(1 3 2 5 4 6))
                  (ui-draw-label 0 60 200 0 '(hint wrap)
                                 "A hint of some words that wraps onto more \
                                  than one line, as hints do")))]
       [bar (ui-alloc-test-window
             "Bar"
             (lambda (ui w h) (ui-toolbar 0 0 w ui-alloc-test-items)))]
       [surface (ui-alloc-test-window
                 "Surface"
                 (lambda (ui w h) (ui-draw-surface 0 0 w 40 '(toolbar))))]
       [none (ui-alloc-test-window "None" (lambda (ui w h) #f))]
       [other (ui-alloc-test-window "Other" (lambda (ui w h) #f))])
  (steps 2)
  (let ([base (ui-alloc-test-least none)]
        [l (ui-alloc-test-least labels)]
        [b (ui-alloc-test-least bare)]
        [f (ui-alloc-test-least full)]
        [c (ui-alloc-test-least charts)]
        [t (ui-alloc-test-least bar)]
        [s (ui-alloc-test-least surface)])
    (for-each close-window! (list labels bare full charts bar surface none
                                  other))
    (steps 1)
    ;; in the hacker edition, where the kit's names and Chez's are names at
    ;; "/" that may be redefined, its arithmetic is calls, which allocate
    ;; some (the flame's walk below, too)
    (check (format "labels centered on half pixels, and cells, allocate \
                    nothing; a table's cells and its headings' tooltips \
                    nothing past its own; a legend, a sparkline and a hint \
                    drawn again nothing; a toolbar's walk over its items \
                    nothing past its surface (~a, ~a past ~a, ~a, ~a past ~a \
                    bytes; a draw with none ~a)"
                   (- l base) f b (- c base) t s base)
           (if test-hacker?
               (and (<= l (+ base 4096)) (<= f (+ b 2048))
                    (<= c (+ base 512)) (<= t (+ s 256)))
               (and (<= l base) (<= f b) (<= c base) (<= t s))))))

;; Widgets whose regions' handlers are made once (ui-on), and their state
;; kept in their ui: tabs, a button, a toolbar of them, a stream and a
;; table that scrolls, its bar shown.
(define ui-alloc-test-stream
  (ui-stream-new 64 1 '(("late" chart-flag))))
(define ui-alloc-test-tabs '(("One" . one) ("Two" . two) ("Three" . three)))
(define ui-alloc-test-numbers (iota 20))
(define (ui-alloc-test-nothing . args) #f)

(let* ([tabs (ui-alloc-test-window
              "Tabs"
              (lambda (ui w h)
                (ui-tabs ui 'tabs 0 0 28 ui-alloc-test-tabs 'one
                         ui-alloc-test-nothing)
                (ui-button ui 'b 200 0 80 28 "Press" ui-alloc-test-nothing)))]
       [stream (ui-alloc-test-window
                "Stream"
                (lambda (ui w h)
                  (ui-stream ui 's ui-alloc-test-stream 0 0 w h 63 0 100 '()
                             '((0 . chart-1)) 3)))]
       [table (ui-alloc-test-window
               "Table"
               (lambda (ui w h)
                 (ui-table ui 't 0 0 w h '((name "Name" 150) (n "N" 100 right))
                           ui-alloc-test-numbers #f ui-alloc-test-nothing
                           (lambda (row key cx cy cw ch flags)
                             (ui-draw-cell cx cy cw ch flags
                                           (ui-number-text row))))))]
       [none (ui-alloc-test-window "None" (lambda (ui w h) #f))]
       [other (ui-alloc-test-window "Other" (lambda (ui w h) #f))])
  (ui-stream-send! ui-alloc-test-stream 0 63 (lambda (seq j) (* 10 seq)))
  ;; the pointer off them all: a row under it has a flag more
  (inject! '(mouse-move 3000 3000))
  (steps 2)
  (let ([base (ui-alloc-test-least none)]
        [t (ui-alloc-test-least tabs)]
        [s (ui-alloc-test-least stream)]
        [b (ui-alloc-test-least table)])
    (for-each close-window! (list tabs stream table none other))
    (ui-stream-release! ui-alloc-test-stream)
    (steps 1)
    ;; the table's bar keeps a few bytes: its thumb's flags; the stream
    ;; counts none under 10.4.1 and 48 bytes under 10.0.0
    (check (format "tabs and a button, a stream drawn again and a table that \
                    scrolls make no closure for their regions and keep what \
                    their handlers read: past a draw with none (~a), they \
                    allocate ~a, ~a and ~a bytes"
                   base (- t base) (- s base) (- b base))
           (if test-hacker?
               (and (<= t (+ base 2048)) (<= s (+ base 2048))
                    (<= b (+ base 4096)))
               (and (<= t base) (<= s (+ base 64)) (<= b (+ base 64)))))))

;; A tree of 3 levels below its root, 4 children each, as a flame and a
;; treemap draw them: (label value child ...).
(define ui-alloc-test-tree
  (let make ([depth 0] [label "all"])
    (cons* label (expt 4 (- 3 depth))
           (if (= depth 3)
               '()
               (map (lambda (i) (make (+ depth 1) (format "~a.~a" label i)))
                    (iota 4))))))

;; The lines a source view shows.
(define ui-alloc-test-lines
  (map (lambda (i) (format "(define (f~a x) (+ x ~a))" i i)) (iota 30)))

(let* ([flame (ui-alloc-test-window
               "Flame"
               (lambda (ui w h)
                 (ui-flame ui 'f 0 0 w h ui-alloc-test-tree car cadr cddr
                           'tip (lambda (node) (car node)))))]
       [treemap (ui-alloc-test-window
                 "Treemap"
                 (lambda (ui w h)
                   (ui-treemap ui 't 0 0 w h ui-alloc-test-tree car cadr cddr
                               'tip (lambda (node) (car node)))))]
       [source (ui-alloc-test-window
                "Source"
                (lambda (ui w h)
                  (ui-source ui 's 0 0 w h ui-alloc-test-lines 'first 1
                             'marked 3)))]
       ;; a scroll view as tall, with its bar, and nothing in it
       [scroll (ui-alloc-test-window
                "Scroll"
                (lambda (ui w h)
                  (ui-scroll ui 's 0 0 w h (lambda (top) (+ top 600)))))]
       [none (ui-alloc-test-window "None" (lambda (ui w h) #f))]
       [other (ui-alloc-test-window "Other" (lambda (ui w h) #f))])
  (steps 2)
  (let ([base (ui-alloc-test-least none)]
        [f (ui-alloc-test-least flame)]
        [t (ui-alloc-test-least treemap)]
        [s (ui-alloc-test-least source)]
        [view (ui-alloc-test-least scroll)])
    (for-each close-window! (list flame treemap source scroll none other))
    (steps 1)
    ;; what is left past a draw with none: a flame's and a treemap's
    ;; handler and the walk to the root shown; a source's scroll view. In
    ;; the hacker edition, where the kit's procedures are names at "/", the
    ;; flame's and the treemap's walks over their boxes, and the source's
    ;; over its lines, allocate up to some KB more; why is not known yet.
    (check (format "a flame and a treemap drawn again find their boxes' \
                    ids, layouts and cut labels kept, and make their \
                    tooltips only when shown; a source view finds its \
                    numbers kept: past a draw with none, the flame and the \
                    treemap allocate a few hundred bytes whatever their \
                    size, and the source what its scroll view does (~a, ~a \
                    and ~a bytes past ~a; the scroll view ~a)"
                   (- f base) (- t base) (- s base) base (- view base))
           (let ([most (if test-hacker? 4096 512)])
             (and (<= (- f base) most) (<= (- t base) most)
                  (<= (- s base) (+ (- view base) most)))))))
