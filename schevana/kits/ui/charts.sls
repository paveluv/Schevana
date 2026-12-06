;;; (schevana kits ui charts) — a part of the ui kit ((schevana kits ui)),
;;; which gives its names: charts: bar and line charts, sparklines and
;;; legends, flames, treemaps, source and streams.

(library (schevana kits ui charts)
  (export
    ui-bar-chart ui-bar-chart-plot* ui-bar-chart-bar ui-draw-bar-chart*
    ui-draw-flame-box* ui-flame ui-draw-treemap-box* ui-treemap
    ui-draw-source-surface* ui-draw-source-line* ui-source ui-stream-rows
    ui-stream-sent ui-stream-new ui-stream-restart! ui-stream-resend!
    ui-stream-release! ui-stream-send! ui-stream-lane* ui-stream-room
    ui-stream-plot* ui-stream-count ui-stream-layout ui-draw-stream* ui-stream
    ui-draw-sparkline ui-draw-sparkline* ui-draw-line-chart ui-draw-line-chart*
    ui-draw-legend ui-draw-legend* ui-legend-size ui-legend-size*)
  (import (chezscheme)
          (only (schevana base) at-load define-hook library-layer plist-ref)
          (only (schevana core) alpha color-default! color-word current-window
                define-paint define-part define-shader-constant
                define-shader-layout draw-line draw-polyline draw-scale
                draw-text fill-box fill-shader font-line-height
                gpu-buffer-release! gpu-buffer-set! make-gpu-buffer point-in?
                stipple stipple? stroke-box text-width theme window-hover
                with-halves with-translation)
          (only (schevana kits text) text-fit)
          (schevana kits ui base))

  (library-layer kits)


  ;;; ------------------------------------------------------------------
  ;;; charts: stacked bars, lines, a sparkline, a legend
  ;;; A series is drawn in the color the app gives it. The kit's chart-1 to
  ;;; chart-8 are settings made from the palette's hues, so that a style can
  ;;; give its own (Genera, which has no color, stipples), and chart-muted-1
  ;;; and chart-muted-2 are two quiet ones for what is not work (time
  ;;; waited, say): a flat gray and a lined one, told apart by their texture
  ;;; in any palette. A mark behind a bar, a share of the bars, the
  ;;; reference lines and a flag over a bar are chart-mark, chart-share,
  ;;; chart-rule and chart-flag; a mark that says all is well is chart-ok, a
  ;;; quiet color, so that a flag stands out from it. A mark that says how
  ;;; much (how long a collection took, say) is chart-level-1, the faintest,
  ;;; to chart-level-8: chart-7 from a fifth to the whole of it.

  (at-load
   (color-default! 'chart-1 'yellow))
  (at-load
   (color-default! 'chart-2 'orange))
  (at-load
   (color-default! 'chart-3 'magenta))
  (at-load
   (color-default! 'chart-4 'green))
  (at-load
   (color-default! 'chart-5 'cyan))
  (at-load
   (color-default! 'chart-6 'teal))
  (at-load
   (color-default! 'chart-7 'red))
  (at-load
   (color-default! 'chart-8 'accent-2))
  (at-load
   (color-default! 'chart-muted-1 (alpha 'text 0.2)))
  (at-load
   (color-default! 'chart-muted-2
                   (stipple (alpha 'text 0.5) (alpha 'text 0.12) "#" "." ".")))
  (at-load
   (color-default! 'chart-mark (alpha 'text 0.12)))
  (at-load
   (color-default! 'chart-share 'accent))
  (at-load
   (color-default! 'chart-rule 'text-faint))
  (at-load
   (color-default! 'chart-flag 'red))
  (at-load
   (color-default! 'chart-ok (alpha 'green 0.55)))
  (at-load
   (color-default! 'chart-level-1 (alpha 'chart-7 7/35)))
  (at-load
   (color-default! 'chart-level-2 (alpha 'chart-7 11/35)))
  (at-load
   (color-default! 'chart-level-3 (alpha 'chart-7 15/35)))
  (at-load
   (color-default! 'chart-level-4 (alpha 'chart-7 19/35)))
  (at-load
   (color-default! 'chart-level-5 (alpha 'chart-7 23/35)))
  (at-load
   (color-default! 'chart-level-6 (alpha 'chart-7 27/35)))
  (at-load
   (color-default! 'chart-level-7 (alpha 'chart-7 31/35)))
  (at-load
   (color-default! 'chart-level-8 (alpha 'chart-7 1)))

  ;; A stacked bar chart, one bar per value (a step, say), the newest at the
  ;; right. bars, oldest first, are (segments . share): segments are ((color
  ;; . value) ...) from the bottom up, and share is how much of the bar to
  ;; show in chart-share (#f for none). Values are exact integers (ns, say),
  ;; so the bars' pixels are worked out in integers. top is the value at the
  ;; chart's top; rules are ((value . label) ...), reference lines labeled
  ;; in a scale at the left. The bar marked (its index, or #f) and the one
  ;; under the pointer show a mark; a left press on a bar calls (on-press
  ;; index). opts: 'tip, a procedure of a bar's index that returns its
  ;; tooltip (asked only for the bar under the pointer), or #f; 'flagged, a
  ;; procedure of a bar's index, true for a bar to flag at the chart's top
  ;; (a late step, say). Returns the index of the bar under the pointer, or
  ;; #f.
  ;; ui-bar-chart-under returns the bar of n that the pointer is over, by
  ;; where the bars are, or #f.
  (define (ui-bar-chart-under ui areas n)
    (let ([plot (cdr (assq 'plot areas))] [win (current-window)]
          [mx (ui-state-mx ui)] [my (ui-state-my ui)])
      (and win (eq? (window-hover win) 'content)
           (point-in? mx my (car plot) (cadr plot) (caddr plot) (cadddr plot))
           (let ([i (- n 1 (exact (floor (/ (- (+ (car plot) (caddr plot)) mx)
                                            (cadr (assq 'bar areas))))))])
             (and (<= 0 i) i)))))

  (define (ui-bar-chart ui id x y w h bars top rules marked on-press . opts)
    (let* ([n (length bars)] [areas (ui-bar-chart-areas x y w h n rules)]
           [plot (cdr (assq 'plot areas))] [win (current-window)]
           [tip-of (plist-ref opts 'tip #f)]
           [flagged? (plist-ref opts 'flagged (lambda (i) #f))]
           [under (and tip-of (ui-bar-chart-under ui areas n))])
      (for-each (lambda (i)
                  (let-values ([(bx bw) (ui-bar-chart-bar areas n i)])
                    (when (>= bx (car plot))
                      (ui-region! ui (list id i) bx (cadr plot) bw (cadddr plot)
                        'doc '((L . "Select"))
                        'tip (and (eqv? i under) (tip-of i))
                        'on (lambda (ev)
                              (and (eq? (car ev) 'press)
                                   (eq? (list-ref ev 3) 'left)
                                   (begin (on-press i) #t)))))))
                (iota n))
      (let* ([r (ui-region-at ui (ui-state-mx ui) (ui-state-my ui))]
             [rid (and r (ui-region-id r))]
             [hover (and win (eq? (window-hover win) 'content) (pair? rid)
                         (equal? (car rid) id) (pair? (cdr rid)) (cadr rid))])
        (ui-draw-bar-chart x y w h '()
                           (map (lambda (b i)
                                  (list (car b) (cdr b)
                                        (cond [(eqv? i hover) 'hover]
                                              [(eqv? i marked) 'marked]
                                              [else #f])
                                        (and (flagged? i) #t)))
                                bars (iota n))
                           top rules)
        hover)))

  ;; A bar chart's pieces for n bars, its scale's labels widest wide, as
  ;; (values px py pw ph bar): the plot, right of the labels and 4 clear of
  ;; the top and right edges, on whole pixels, and the bars' width, in whole
  ;; pixels, at least 1 and at most 6. They are values, not a list, so that
  ;; a chart drawn again allocates nothing for them.
  (define-part (ui-bar-chart-plot x y w h n widest)
    (let* ([px (exact (ceiling (+ x 12 widest)))]
           [py (exact (ceiling (+ y 4)))]
           [pw (max 0 (exact (floor (- (+ x w) 4 px))))]
           [ph (max 0 (exact (floor (- (+ y h) py))))])
      (values px py pw ph (max 1 (min 6 (quotient pw (max n 1)))))))

  ;; Returns a bar chart's pieces as ((plot x y w h) (bar w)), for n bars
  ;; and its rules (ui-bar-chart-plot).
  (define (ui-bar-chart-areas x y w h n rules)
    (let-values ([(px py pw ph bar)
                  (ui-bar-chart-plot x y w h n
                                     (ui-chart-scale-width rules '()))])
      (list (list 'plot px py pw ph) (list 'bar bar))))

  ;; Returns how wide the labels in a chart's scale are: rules' ((value .
  ;; label) ...) and strips' ((label color ...) ...; a label may be #f), in
  ;; 'ui-small, 0 for none.
  (define (ui-chart-scale-width rules strips)
    (let loop ([rs rules] [ss strips] [most 0])
      (cond [(pair? rs)
             (loop (cdr rs) ss (max most (text-width (cdar rs) 'ui-small)))]
            [(pair? ss)
             (loop rs (cdr ss) (if (caar ss)
                                   (max most (text-width (caar ss) 'ui-small))
                                   most))]
            [else most])))

  ;; Returns bar i of n by the areas, as (values x w): the newest is at the
  ;; plot's right, and a bar left of the plot does not fit.
  (define (ui-bar-chart-bar areas n i)
    (let ([plot (cdr (assq 'plot areas))] [bw (cadr (assq 'bar areas))])
      (values (+ (car plot) (- (caddr plot) (* bw (- n i)))) bw)))

  ;; bars: each is (segments share mark flag), with mark hover, marked or
  ;; #f, and flag true for a strip at the plot's top over the bar. The
  ;; segments of one color are filled together. A segment's top is where
  ;; the sum up to it rounds down to, in whole pixels, so that a bar's
  ;; segments meet.
  (define-part (ui-draw-bar-chart x y w h flags bars top rules)
    (let* ([n (length bars)] [areas (ui-bar-chart-areas x y w h n rules)]
           [plot (cdr (assq 'plot areas))] [px (car plot)] [py (cadr plot)]
           [pw (caddr plot)] [ph (cadddr plot)] [bottom (+ py ph)]
           [high (lambda (v) (if (> top 0) (div (* ph (min v top)) top) 0))]
           [rects (make-eq-hashtable)]   ; color -> ((x y w h) ...)
           [colors '()])                 ; the series' colors, in order
      (define (rect! color r)
        (unless (or (hashtable-contains? rects color)
                    (memq color '(chart-mark chart-share chart-flag)))
          (set! colors (cons color colors)))
        (hashtable-update! rects color (lambda (rs) (cons r rs)) '()))
      (ui-draw-surface x y w h '(well))
      (for-each
       (lambda (bar i)
         (let-values ([(bx bw) (ui-bar-chart-bar areas n i)])
           (when (>= bx px)
             (let ([gap (if (>= bw 3) 1 0)])
               (when (caddr bar) (rect! 'chart-mark (list bx py bw ph)))
               (fold-left (lambda (sum s)
                            (let* ([below (high sum)]
                                   [above (high (+ sum (cdr s)))])
                              (when (> above below)
                                (rect! (car s)
                                       (list bx (- bottom above) (- bw gap)
                                             (- above below))))
                              (+ sum (cdr s))))
                          0 (car bar))
               (when (cadr bar)
                 (let ([sh (high (cadr bar))])
                   (rect! 'chart-share
                          (list bx (- bottom sh) (- bw gap) sh))))
               (when (cadddr bar)
                 (rect! 'chart-flag (list bx py (- bw gap) 3)))))))
       bars (iota n))
      ;; The marks go under the series, and the share and the flags over
      ;; them.
      (for-each (lambda (c)
                  (let ([rs (hashtable-ref rects c '())])
                    (for-each (lambda (r)
                                (fill-box (car r) (cadr r) (caddr r) (cadddr r)
                                          c))
                              rs)))
                (append '(chart-mark) (reverse colors)
                        '(chart-share chart-flag)))
      (ui-draw-bar-chart-rules x px py pw ph top rules)))

  ;; Draws a chart's reference lines over its bars, the plot px py pw ph,
  ;; and their labels in its scale. A rule at #f only widens the labels'
  ;; room, so that charts stacked one over another can line their bars up.
  ;; A line lies along the middle of a row of pixels, half a pixel down
  ;; (with-halves), with its label centered on it.
  (define (ui-draw-bar-chart-rules x px py pw ph top rules)
    (let ([bottom (+ py ph)] [lh (font-line-height 'ui-small)])
      (let each ([rs rules])
        (when (pair? rs)
          (when (caar rs)
            (let ([ly (- bottom (if (> top 0)
                                    (div (* ph (min (caar rs) top)) top)
                                    0))])
              (with-halves (0 1)
                (draw-line px ly (+ px pw) ly 'chart-rule))
              (ui-with-centered (lx ty) ((+ x 6) ly 0 1 0 lh)
                (draw-text lx (ui-text-y ty 'ui-small) (cdar rs) 'text-faint
                           'ui-small))))
          (each (cdr rs))))))

  ;;; ------------------------------------------------------------------
  ;;; flames: where a total goes, level by level. A tree is drawn as boxes
  ;;; in rows, the root across the top and each node's children under it,
  ;;; a box as wide as its value's share of the root shown. A press on a
  ;;; box makes it the root shown, and a press on the root shown goes back
  ;;; out one level.
  ;;;
  ;;;   (ui-flame ui 'id x y w h tree label value children 'tip tip)
  ;;;
  ;;; tree is the app's own value, and label, value and children read a
  ;;; node of it: a string, a number no less than its children's together,
  ;;; and a list.

  ;; A flame's box: an outline and a name, so that it reads in one bit too,
  ;; and filled while the pointer is over it or it is selected. flags may
  ;; have hover and selected; depth counts from the root shown. The label
  ;; is drawn where it fits.
  (define-part (ui-draw-flame-box x y w h flags label depth)
    (when (or (memq 'selected flags) (memq 'hover flags))
      (fill-box x y (max 1 (- w 1)) (- h 1)
                (if (memq 'selected flags) 'chart-level-4 'chart-level-2)
                2))
    (when (>= w 3)
      (stroke-box x y (- w 1) (- h 1) 'chart-rule 1 2))
    (when (>= w (+ 10 (text-width label 'ui-small)))
      (draw-text (+ x 5)
                 (+ y (quotient (- h (font-line-height 'ui-small)) 2))
                 label 'text 'ui-small)))

  (define (ui-flame-row-height) (+ (font-line-height 'ui-small) 7))

  ;; opts: 'tip (node), a box's tooltip or #f; 'on-pick (node), called on a
  ;; left press on a box; 'selected, the node drawn as selected (eq?);
  ;; 'key (node), what tells a node from its siblings, its label by
  ;; default. The root shown is kept as the keys on the way to it, so it
  ;; stays the same node while the tree is made anew around it. Rows past
  ;; the height and boxes under two pixels are left out. Returns the node
  ;; under the pointer, or #f. A box's id, (id box path), path being the
  ;; keys from the tree's root to its node, is made once for the node
  ;; (ui-node-id), its tooltip only when it shows, and one handler
  ;; serves every box, so that a tree drawn again allocates nothing here.
  (define (ui-flame ui id x y w h tree label value children . opts)
    (let* ([tip (plist-ref opts 'tip #f)]
           [selected (plist-ref opts 'selected #f)]
           [key (or (plist-ref opts 'key #f) label)]
           [rh (ui-flame-row-height)]
           [pick (ui-node-pick ui id (plist-ref opts 'on-pick #f))]
           [way-id (ui-id ui id 'way)]
           ;; the root shown, and the keys that still lead somewhere
           [way (let walk ([node tree] [keys (ui-memo ui way-id '())]
                           [taken '()])
                  (let ([next (and (pair? keys)
                                   (find (lambda (c)
                                           (equal? (key c) (car keys)))
                                         (children node)))])
                    (if next
                        (walk next (cdr keys) (cons (car keys) taken))
                        (cons node (reverse taken)))))]
           [root (car way)] [keys (cdr way)])
      (ui-memo! ui way-id keys)
      (vector-set! pick 1 keys)
      (vector-set! pick 2 #f)
      (let draw ([node root] [depth 0] [bx x] [bw w]
                 [bid (ui-node-id ui id root #f keys)])
        (when (and (>= bw 2) (<= (* (+ depth 1) rh) h))
          (let* ([by (+ y (* depth rh))]
                 [hover? (ui-hover? ui bx by bw rh)]
                 [selected? (eq? node selected)])
            (when hover? (vector-set! pick 2 node))
            (ui-draw-flame-box bx by bw rh
                               (cond [(and hover? selected?) '(hover selected)]
                                     [hover? '(hover)]
                                     [selected? '(selected)]
                                     [else '()])
                               (label node) depth)
            (ui-region-item-set!
             (ui-region!* ui bid bx by bw rh ui-node-on 'keep tip #f #f '() #f)
             node)
            (let ([total (value node)])
              (when (> total 0)
                (let each ([cs (children node)] [sum 0])
                  (unless (null? cs)
                    (let* ([v (value (car cs))]
                           [x0 (+ bx (ui-flame-share bw sum total))]
                           [x1 (+ bx (ui-flame-share bw (+ sum v) total))])
                      (draw (car cs) (+ depth 1) x0 (- x1 x0)
                            (ui-node-id ui id (car cs) bid
                                             (key (car cs))))
                      (each (cdr cs) (+ sum v))))))))))
      (vector-ref pick 2)))

  ;; What a flame's or a treemap's boxes' handler reads, made once for it
  ;; and kept in its ui: #(on-pick keys under), the keys of the root shown,
  ;; and the node under the pointer as the draw finds it.
  (define (ui-node-pick ui id on-pick)
    (let* ([key (ui-id ui id 'pick)]
           [v (or (ui-memo ui key #f)
                  (let ([v (make-vector 3 #f)]) (ui-memo! ui key v) v))])
      (vector-set! v 0 on-pick)
      v))

  ;; A box's handler, made once: a left press on a box makes it the root
  ;; shown, and one on the root shown goes back out a level. The box's
  ;; node is its region's item, and its path its id's last.
  (define (ui-node-on ev r)
    (and (eq? (car ev) 'press) (eq? (list-ref ev 3) 'left)
         (let* ([ui (ui-region-ui r)] [id (car (ui-region-id r))]
                [v (ui-memo ui (ui-id ui id 'pick) #f)]
                [node (ui-region-item r)]
                [path (caddr (ui-region-id r))]
                [keys (vector-ref v 1)])
           (when (vector-ref v 0) ((vector-ref v 0) node))
           (ui-memo! ui (ui-id ui id 'way)
                     (if (and (pair? path) (equal? path keys))
                         (reverse (cdr (reverse path)))
                         path))
           #t)))

  ;; Returns how far into a box bw wide the part sum of total ends, in
  ;; whole pixels: with whole numbers, no fraction is made.
  (define (ui-flame-share bw sum total)
    (if (and (fixnum? sum) (fixnum? total) (fixnum? bw)
             (< (abs sum) (quotient (most-positive-fixnum) (max 1 bw))))
        (quotient (* bw sum) total)
        (ui-whole (/ (* bw sum) total))))

  ;; Returns the id of node's box in flame id, made once for the node: its
  ;; path is its parent's (that of parent-id) with its own key, or for the
  ;; root shown, keys. The ids are kept by their nodes, and go with them:
  ;; a flame's and a treemap's boxes.
  (define (ui-node-id ui id node parent-id k)
    (let* ([ids-id (ui-id ui id 'box-ids)]
           [ids (or (ui-memo ui ids-id #f)
                    (let ([t (make-weak-eq-hashtable)])
                      (ui-memo! ui ids-id t)
                      t))])
      (or (eq-hashtable-ref ids node #f)
          (let ([bid (list id 'box (if parent-id
                                       (append (caddr parent-id) (list k))
                                       k))])
            (eq-hashtable-set! ids node bid)
            bid))))

  ;;; ------------------------------------------------------------------
  ;;; treemaps: where a total goes, as areas. A tree is drawn as boxes,
  ;;; each as big as its value's share of its parent's, laid out
  ;;; squarified (Bruls, Huizing and van Wijk, 2000: rows along the
  ;;; shorter side, each as long as keeps its boxes nearest to squares),
  ;;; and each box's children inside it, under its name. The root shown is
  ;;; a strip across the top, its children below it, and theirs inside
  ;;; them. A press on a box makes it the root shown, and a press on the
  ;;; strip goes back out one level.
  ;;;
  ;;;   (ui-treemap ui 'id x y w h tree label value children 'tip tip)
  ;;;
  ;;; tree, label, value and children are as a flame has them.

  ;; A treemap's box: an outline and a name, as a flame's box, filled while
  ;; the pointer is over it and none of its children, or it is selected.
  ;; flags may have hover and selected; depth is 0 for the root shown's
  ;; strip, 1 for its children and 2 for theirs. The name goes at the top
  ;; left, cut to fit.
  (define-part (ui-draw-treemap-box x y w h flags label depth)
    (when (or (memq 'selected flags) (memq 'hover flags))
      (fill-box x y (max 1 (- w 1)) (max 1 (- h 1))
                (if (memq 'selected flags) 'chart-level-4 'chart-level-2)
                2))
    (when (and (>= w 3) (>= h 3))
      (stroke-box x y (- w 1) (- h 1) 'chart-rule 1 2))
    (when (and (>= w 24) (>= h (+ (font-line-height 'ui-small) 2)))
      (draw-text (+ x 5) (+ y 2) (text-fit label (- w 10) 'ui-small)
                 'text 'ui-small)))

  ;; The height of a box's name, which its children lie under.
  (define (ui-treemap-header-height) (+ (font-line-height 'ui-small) 4))

  ;; Returns boxes for areas, the largest first, laid in x y w h in rows
  ;; along its shorter side: (x y w h) each, in the areas' order. Areas
  ;; that add up to less than the room leave the rest of it empty.
  (define (ui-treemap-layout areas x y w h)
    (define (worst row side)
      (let ([s (apply + row)] [hi (apply max row)] [lo (apply min row)])
        (max (/ (* side side hi) (* s s)) (/ (* s s) (* side side lo)))))
    (let loop ([areas areas] [x x] [y y] [w w] [h h] [acc '()])
      (if (or (null? areas) (<= w 0) (<= h 0))
          (append (reverse acc) (map (lambda (a) (list x y 0 0)) areas))
          (let* ([side (min w h)]
                 [row (let grow ([row (list (car areas))] [rest (cdr areas)])
                        (if (and (pair? rest)
                                 (<= (worst (cons (car rest) row) side)
                                     (worst row side)))
                            (grow (cons (car rest) row) (cdr rest))
                            (reverse row)))]
                 [thick (/ (apply + row) side)]
                 [rest (list-tail areas (length row))])
            (if (>= w h)
                ;; a column at the left, its boxes down it
                (let place ([r row] [at y] [acc acc])
                  (if (null? r)
                      (loop rest (+ x thick) y (- w thick) h acc)
                      (let ([len (/ (car r) thick)])
                        (place (cdr r) (+ at len)
                               (cons (list x at thick len) acc)))))
                ;; a row at the top, its boxes along it
                (let place ([r row] [at x] [acc acc])
                  (if (null? r)
                      (loop rest x (+ y thick) w (- h thick) acc)
                      (let ([len (/ (car r) thick)])
                        (place (cdr r) (+ at len)
                               (cons (list at y len thick) acc))))))))))

  ;; opts: 'tip (node), a box's tooltip or #f; 'on-pick (node), called on a
  ;; left press on a box; 'selected, the node drawn as selected (eq?);
  ;; 'key (node), what tells a node from its siblings, its label by
  ;; default. The root shown is kept as a flame keeps it. Boxes under two
  ;; pixels are left out. Returns the node under the pointer, or #f. As a
  ;; flame's, a box's id is made once for its node, its tooltip only when
  ;; it shows, and one handler serves every box; a node's children are
  ;; laid out again only when the node or its box changes.
  (define (ui-treemap ui id x y w h tree label value children . opts)
    (let* ([tip (plist-ref opts 'tip #f)]
           [selected (plist-ref opts 'selected #f)]
           [key (or (plist-ref opts 'key #f) label)]
           [hh (ui-treemap-header-height)]
           [pick (ui-node-pick ui id (plist-ref opts 'on-pick #f))]
           [way-id (ui-id ui id 'way)]
           [layouts-id (ui-id ui id 'layouts)]
           [layouts (or (ui-memo ui layouts-id #f)
                        (let ([t (make-weak-eq-hashtable)])
                          (ui-memo! ui layouts-id t)
                          t))]
           [way (let walk ([node tree] [keys (ui-memo ui way-id '())]
                           [taken '()])
                  (let ([next (and (pair? keys)
                                   (find (lambda (c)
                                           (equal? (key c) (car keys)))
                                         (children node)))])
                    (if next
                        (walk next (cdr keys) (cons (car keys) taken))
                        (cons node (reverse taken)))))]
           [root (car way)] [keys (cdr way)])
      ;; the boxes of node's children in bx by bw bh, the largest first, as
      ;; ((child x y w h) ...) in whole pixels, those under two left out:
      ;; laid out the first time, and kept for node while its box stays
      (define (lay node bx by bw bh)
        (let ([kept (eq-hashtable-ref layouts node #f)])
          (if (and kept
                   (eqv? (vector-ref kept 0) bx) (eqv? (vector-ref kept 1) by)
                   (eqv? (vector-ref kept 2) bw) (eqv? (vector-ref kept 3) bh))
              (vector-ref kept 4)
              (let ([boxes (ui-treemap-lay node bx by bw bh value children)])
                (eq-hashtable-set! layouts node (vector bx by bw bh boxes))
                boxes))))
      (define (flags over? node)
        (let ([selected? (eq? node selected)])
          (cond [(and over? selected?) '(hover selected)]
                [over? '(hover)]
                [selected? '(selected)]
                [else '()])))
      ;; draws node's box at bx by bw bh, and its children inside it until
      ;; depth 2
      (define (draw node depth bx by bw bh bid)
        (let* ([inside (if (< depth 2)
                           (lay node (+ bx 2) (+ by hh) (- bw 4) (- bh hh 2))
                           '())]
               [over? (and (ui-hover? ui bx by bw bh)
                           (let none ([bs inside])
                             (or (null? bs)
                                 (let ([b (cdar bs)])
                                   (and (not (ui-hover? ui (car b) (cadr b)
                                                        (caddr b) (cadddr b)))
                                        (none (cdr bs)))))))])
          (when over? (vector-set! pick 2 node))
          (ui-draw-treemap-box bx by bw bh (flags over? node) (label node)
                               depth)
          (ui-region-item-set!
           (ui-region!* ui bid bx by bw bh ui-node-on 'keep tip #f #f '() #f)
           node)
          (let each ([bs inside])
            (unless (null? bs)
              (let ([b (car bs)])
                (draw (car b) (+ depth 1) (cadr b) (caddr b) (cadddr b)
                      (car (cddddr b))
                      (ui-node-id ui id (car b) bid (key (car b))))
                (each (cdr bs)))))))
      (ui-memo! ui way-id keys)
      (vector-set! pick 1 keys)
      (vector-set! pick 2 #f)
      ;; the root shown: a strip whose press goes back out
      (let ([over? (ui-hover? ui x y w hh)]
            [rid (ui-node-id ui id root #f keys)])
        (when over? (vector-set! pick 2 root))
        (ui-draw-treemap-box x y w hh (flags over? root) (label root) 0)
        (ui-region-item-set!
         (ui-region!* ui rid x y w hh ui-node-on 'keep tip #f #f '() #f)
         root)
        (let each ([bs (lay root x (+ y hh 2) w (- h hh 2))])
          (unless (null? bs)
            (let ([b (car bs)])
              (draw (car b) 1 (cadr b) (caddr b) (cadddr b) (car (cddddr b))
                    (ui-node-id ui id (car b) rid (key (car b))))
              (each (cdr bs))))))
      (vector-ref pick 2)))

  ;; Returns the boxes of node's children in bx by bw bh, the largest
  ;; first, as ((child x y w h) ...) in whole pixels, those under two left
  ;; out.
  (define (ui-treemap-lay node bx by bw bh value children)
    (let* ([kids (sort (lambda (a b) (> (value a) (value b)))
                       (filter (lambda (c) (> (value c) 0)) (children node)))]
           [total (max (value node) (apply + (map value kids)))])
      (if (or (null? kids) (<= total 0) (< bw 4) (< bh 4))
          '()
          (filter
           (lambda (b) (and (>= (caddr (cdr b)) 2) (>= (cadddr (cdr b)) 2)))
           (map (lambda (c box)
                  (let ([x0 (round (car box))] [y0 (round (cadr box))])
                    (list c (exact x0) (exact y0)
                          (exact (- (round (+ (car box) (caddr box))) x0))
                          (exact (- (round (+ (cadr box) (cadddr box))) y0)))))
                kids
                (ui-treemap-layout
                 (map (lambda (c) (inexact (/ (* bw bh (value c)) total)))
                      kids)
                 bx by bw bh))))))

  ;;; ------------------------------------------------------------------
  ;;; source: lines of a program's text in the mono font, scrolling, with
  ;;; their numbers at the left when the first one's is given, and one line
  ;;; marked.

  ;; What the lines lie on.
  (define-part (ui-draw-source-surface x y w h flags)
    (fill-box x y w h 'bg-1 3))

  ;; A line of source at x, y, w wide: its number, or #f for none; its
  ;; note, or #f, ending at x + note-end; and its text, from x + gutter.
  ;; flags may have marked.
  (define-part (ui-draw-source-line x y w h flags number note note-end gutter
                                    text)
    (when (memq 'marked flags) (fill-box x y w h (alpha 'accent 0.25) 2))
    (when number
      (draw-text x y (ui-number-text number) 'text-faint 'mono-small))
    (when note
      (draw-text (- (+ x note-end) (text-width note 'mono-small)) y note
                 'text-dim 'mono-small))
    (draw-text (+ x gutter) y text 'text 'mono-small))

  ;; opts: 'first, the number of the first line, which gives the lines
  ;; their numbers; 'marked, the index of the line marked, from 0; 'notes,
  ;; a note for each line (a string, or #f for none), in a column of its
  ;; own after the numbers: how often the line ran, say.
  ;; The lines are walked in place, and their numbers' text is the kit's
  ;; (ui-number-text), so that a source drawn again allocates nothing.
  (define (ui-source ui id x y w h lines . opts)
    (define (opt name) (let ([o (memq name opts)]) (and o (cadr o))))
    (let* ([lh (font-line-height 'mono-small)]
           [left (+ x (max 8 (ui-scrollbar-inset 'left)))]
           [first (opt 'first)] [marked (opt 'marked)]
           [notes (opt 'notes)]
           [n (length lines)]
           [numbers (if first
                        (+ 12 (text-width (ui-number-text (+ first n))
                                          'mono-small))
                        0)]
           [note-w (if notes
                       (fold-left (lambda (most n)
                                    (if n (max most (text-width n 'mono-small))
                                        most))
                                  0 notes)
                       0)]
           [gutter (+ numbers (if (> note-w 0) (+ note-w 12) 0))])
      (ui-draw-source-surface x y w h '())
      (ui-scroll ui id x y w h
        (lambda (top)
          (let loop ([ls lines] [ns notes] [k 0])
            (unless (null? ls)
              (let ([ly (+ top 6 (* k lh))])
                (when (and (> (+ ly lh) y) (< ly (+ y h)))
                  (ui-draw-source-line
                   left ly (- (+ x w) left 8) lh
                   (if (eqv? k marked) '(marked) '())
                   (and first (+ first k)) (and (pair? ns) (car ns))
                   (+ numbers note-w) gutter (car ls))))
              (loop (cdr ls) (if (pair? ns) (cdr ns) ns) (+ k 1))))
          (+ top 12 (* lh n))))))

  ;;; ------------------------------------------------------------------
  ;;; streams: a chart of what keeps coming, one bar per moment, the newest
  ;;; at the right. Its rows are on the GPU and a paint draws them, so a new
  ;;; moment costs a row of numbers, and the chart costs one record, however
  ;;; many bars flow past. A moment is named by its seq, which only grows.
  ;;;
  ;;;   (define s (ui-stream-new 2048 columns '(("late" chart-flag))))
  ;;;   (ui-stream-send! s oldest newest (lambda (seq j) ...))
  ;;;   (ui-stream ui 'id s x y w h newest oldest top rules stack bar ...)
  ;;;   (ui-stream-release! s)    when its window closes, to free at once
  ;;;
  ;;; A row is its columns' numbers, then one word per strip. A strip is a
  ;;; thin lane over the bars, (label color ...), with the label #f for none;
  ;;; its word says which of its colors a moment has, counting from 1, or 0
  ;;; for none.

  ;; The record has a name of its own, since ui-stream names the widget.
  (define-record-type (ui-stream-record make-ui-stream ui-stream?)
    (nongenerative schevana-ui-stream-2)
    (fields (immutable rows ui-stream-rows)
            (immutable columns ui-stream-columns)
            (immutable strips ui-stream-strips)
            ;; the rows, made when first sent
            (mutable buffer ui-stream-buffer ui-stream-buffer-set!)
            ;; what the paint colors them with, and after the colors the
            ;; newest moment's row and how many moments show
            (mutable palette ui-stream-palette ui-stream-palette-set!)
            ;; the newest moment the rows have
            (mutable sent ui-stream-sent ui-stream-sent-set!)
            ;; the paint's sizes in device pixels, by what they were made
            ;; from: #(scale pw ph bw lane-h lane-gap room w h bar gap cell
            ;; lanes-h lanes-gap room-px), or #f
            (mutable sizes ui-stream-sizes ui-stream-sizes-set!)))

  (define (ui-stream-new rows columns strips)
    (make-ui-stream rows columns strips #f #f -1 #f))

  ;; Where the palette keeps the newest moment's row, and next to it how
  ;; many moments show: after the colors.
  (define (ui-stream-info-at s)
    (ui-stream-color-at s (+ (ui-stream-columns s) (ui-stream-colors s))))

  ;; The largest a column's number can be, since the paint adds up a row in
  ;; 32 bits.
  (define ui-stream-most 100000000)

  (define (ui-stream-words s)
    (+ (ui-stream-columns s) (length (ui-stream-strips s))))

  (define (ui-stream-colors s)
    (fold-left (lambda (n strip) (+ n (length (cdr strip)))) 0
               (ui-stream-strips s)))

  ;; The moments begin again: the next send sends all it is given, whatever
  ;; was sent before.
  (define (ui-stream-restart! s) (ui-stream-sent-set! s -1))

  ;; The moments from seq on are sent again at the next send, with their
  ;; words read again: for moments still changing.
  (define (ui-stream-resend! s seq)
    (when (>= (ui-stream-sent s) seq) (ui-stream-sent-set! s (- seq 1))))

  (define (ui-stream-release! s)
    (when (ui-stream-buffer s)
      (gpu-buffer-release! (ui-stream-buffer s))
      (gpu-buffer-release! (ui-stream-palette s))
      (ui-stream-buffer-set! s #f)
      (ui-stream-palette-set! s #f)
      (ui-stream-sent-set! s -1)))

  ;; Sends the rows of the moments after those already sent, up to newest:
  ;; as many as the stream holds, and none before oldest. (word-of seq j)
  ;; gives word j of a moment's row. A newest behind what was sent means the
  ;; history began again.
  (define (ui-stream-send! s oldest newest word-of)
    (unless (ui-stream-buffer s)
      (ui-stream-buffer-set! s (make-gpu-buffer (* (ui-stream-rows s)
                                                   (ui-stream-words s))))
      (ui-stream-palette-set! s (make-gpu-buffer
                                 (+ 2 (ui-stream-info-at s)))))
    (when (< newest (ui-stream-sent s)) (ui-stream-sent-set! s -1))
    (let ([rows (ui-stream-rows s)] [words (ui-stream-words s)]
          [columns (ui-stream-columns s)] [buffer (ui-stream-buffer s)]
          ;; What strip k's words start from, among the strips' colors.
          [base (lambda (k)
                  (let loop ([ss (ui-stream-strips s)] [k k] [at 0])
                    (if (= k 0)
                        at
                        (loop (cdr ss) (- k 1) (+ at (length (cdar ss)))))))])
      (do ([seq (max (+ (ui-stream-sent s) 1) (- newest rows -1) oldest)
                (+ seq 1)])
          ((> seq newest) (ui-stream-sent-set! s newest))
        (let ([at (* words (modulo seq rows))])
          (do ([j 0 (+ j 1)]) ((= j words))
            (let ([v (word-of seq j)])
              (gpu-buffer-set!
               buffer (+ at j)
               (cond [(< j columns) (max 0 (min ui-stream-most v))]
                     [(eqv? v 0) 0]
                     [else (+ v (base (- j columns)))]))))))))

  ;; The palette is what the bars are drawn in: the stack, from the bottom
  ;; up, as its columns' numbers, with room for every column; then the
  ;; colors, the stack's in its order, again with room for every column, and
  ;; after them the strips'.
  ;; A color is its word; or, for a stipple, its ink's word, its paper's,
  ;; how many cells it has across and down (none for a plain color), and a
  ;; word for each of its rows, the row's first cell in the lowest bit.
  (define-shader-layout ui-stream-color palette (ink paper across down))
  (define ui-stream-color-most-rows 16)
  (define ui-stream-color-most-across 32)
  (define-shader-constant ui-stream-color-room
    (+ ui-stream-color-words ui-stream-color-most-rows))

  ;; Returns where the palette's color i is.
  (define (ui-stream-color-at s i)
    (+ (ui-stream-columns s) (* i ui-stream-color-room)))

  ;; Sets the palette's color i: a color, or #f, which draws nothing. A
  ;; stipple of more cells than there is room for is drawn as the gray it
  ;; comes to.
  (define (ui-stream-color! s i color)
    (let* ([c (let given ([c color]) (if (symbol? c) (given (theme c)) c))]
           [rows (if (stipple? c) (cdddr c) '())]
           [cells? (and (pair? rows)
                        (<= (length rows) ui-stream-color-most-rows)
                        (<= (string-length (car rows))
                            ui-stream-color-most-across))]
           [at (ui-stream-color-at s i)]
           [set (lambda (j v)
                  (gpu-buffer-set! (ui-stream-palette s) (+ at j) v))]
           [word (lambda (c) (if c (color-word c) 0))])
      (set ui-stream-color-ink (word (if cells? (cadr c) c)))
      (set ui-stream-color-across (if cells? (string-length (car rows)) 0))
      (when cells?
        (set ui-stream-color-paper (word (caddr c)))
        (set ui-stream-color-down (length rows))
        (for-each (lambda (row j)
                    (set (+ ui-stream-color-words j)
                         (fold-right (lambda (cell bits)
                                       (+ bits bits
                                          (if (char=? cell #\#) 1 0)))
                                     0 (string->list row))))
                  rows (iota (length rows))))))

  ;; Returns the stream's paint's sizes in device pixels at scale (see
  ;; ui-stream-sizes), made again only when what they come from changes, so
  ;; that a stream drawn again makes no flonum.
  (define (ui-stream-sizes! s scale pw ph bw lane-h lane-gap room)
    (let ([z (ui-stream-sizes s)])
      (if (and z (fl= (vector-ref z 0) scale) (eqv? (vector-ref z 1) pw)
               (eqv? (vector-ref z 2) ph) (eqv? (vector-ref z 3) bw)
               (eqv? (vector-ref z 4) lane-h) (eqv? (vector-ref z 5) lane-gap)
               (eqv? (vector-ref z 6) room))
          z
          (let ([px (lambda (v) (exact (round (* scale v))))])
            (let ([z (vector scale pw ph bw lane-h lane-gap room (px pw) (px ph)
                             (inexact (* scale bw))
                             (if (>= bw 3) (inexact scale) 0.0)
                             (inexact scale) (px lane-h) (px lane-gap)
                             (px room))])
              (ui-stream-sizes-set! s z)
              z)))))

  ;; From the right, one bar per moment; up each bar, its columns as the
  ;; palette stacks them; over the bars, the strips. A stipple's cells are
  ;; logical pixels, counted from the box's corner.
  (define-paint (ui-stream-bars x y)
    ([moments fx-buffer]
     [palette fx-buffer]
     [stacked fixnum]      ; how many entries the stack holds
     [columns fixnum]      ; the numbers a row starts with
     [rows fixnum]         ; the ring's rows
     [row-words fixnum]
     [info fixnum]         ; where the palette keeps the newest moment's
                           ; row and how many moments show
     [w fixnum]
     [h fixnum]
     [top fixnum]          ; the number the bars' top stands for
     [bar flonum]          ; a bar's width, in device pixels
     [gap flonum]          ; the space clear at its right
     [strips fixnum]
     [strip-h fixnum]      ; a strip's height, its gap included
     [strip-gap fixnum]
     [bars-at fixnum]      ; where the bars' room starts, under the strips
     [cell flonum])        ; a stipple's cell, in device pixels
    (let* ([newest (fx-ref palette info)]
           [shown (fx-ref palette (fx+ info 1))]
           [d (fl- (fl- (fixnum->flonum w) 0.5) (fixnum->flonum x))]
           [col (flonum->fixnum (flfloor (fl/ d bar)))]
           [within (fl- d (fl* (fixnum->flonum col) bar))]
           [row (fx* (fxmod (fx- newest col) rows) row-words)]
           [lanes (fx* strips strip-h)])
      (define (spent k)
        (fx-ref moments (fx+ row (fx-ref palette k))))
      ;; which of a stipple's n cells device pixel d is in, as the core's
      ;; tiles have it
      (define (cell-at d n)
        (fxmod (fx- (flonum->fixnum
                     (flceiling (fl/ (fl+ (fixnum->flonum d) 0.5) cell)))
                    1)
               n))
      (let* ([color   ; which of the palette's, -1 for none
              (cond
                [(or (fx>= col shown) (fl< within gap)) -1]
                [(fx< y bars-at)
                 (if (fx< y lanes)
                     (let ([mark (fx-ref moments
                                         (fx+ row columns
                                              (fxquotient y strip-h)))])
                       (if (or (fx= mark 0)
                               (fx>= (fxmod y strip-h)
                                     (fx- strip-h strip-gap)))
                           -1
                           (fx+ columns (fx- mark 1))))
                     -1)]
                [else
                 (let ([at (fl* (fl/ (fl- (fixnum->flonum (fx- h y)) 0.5)
                                     (fixnum->flonum (fx- h bars-at)))
                                (fixnum->flonum top))])
                   (do-bounded 12
                       ([k 0 (fx+ k 1)]
                        [sum (spent 0) (fx+ sum (spent (fx+ k 1)))])
                     ((or (fx>= k stacked) (fl> (fixnum->flonum sum) at))
                      (if (fx>= k stacked) -1 k))))])]
             [at (fx+ columns (fx* color ui-stream-color-room))])
        (cond
          [(fx< color 0) 0]
          [(or (fx= (ui-stream-color-across at) 0)
               (fx= 1
                    (fxand 1
                           (fxsrl (fx-ref palette
                                          (fx+ at ui-stream-color-words
                                               (cell-at
                                                y
                                                (ui-stream-color-down at))))
                                  (cell-at x (ui-stream-color-across at))))))
           (ui-stream-color-ink at)]
          [else (ui-stream-color-paper at)]))))

  ;; Returns a strip's height and the space clear under it: a labeled strip
  ;; takes a line.
  (define-part (ui-stream-lane strips)
    (if (exists car strips)
        (values (font-line-height 'ui-small) 3)
        (values 3 0)))

  ;; Returns how far down the bars' room starts: labeled strips leave half a
  ;; line more, for the label of a rule at the bars' top.
  (define (ui-stream-room strips)
    (let-values ([(lane-h lane-gap) (ui-stream-lane strips)])
      (+ (* lane-h (length strips))
         (if (exists car strips)
             (quotient (font-line-height 'ui-small) 2)
             0))))

  ;; A stream's pieces for n moments, as (values px py pw ph bar room): a
  ;; bar chart's (ui-bar-chart-plot), with room left for the strips' labels
  ;; too, and how far under the plot's top the bars start, under the
  ;; strips.
  (define-part (ui-stream-plot s x y w h n rules)
    (let ([strips (ui-stream-strips s)])
      (let-values ([(px py pw ph bar)
                    (ui-bar-chart-plot x y w h n
                                       (ui-chart-scale-width rules strips))])
        (values px py pw ph bar (ui-stream-room strips)))))

  ;; (ui-fill! list v ...) sets the list's first elements to v ...
  (define-syntax ui-fill!
    (syntax-rules ()
      [(_ l) (void)]
      [(_ l v more ...)
       (let ([p l]) (set-car! p v) (ui-fill! (cdr p) more ...))]))

  ;; Returns a stream's pieces, as ((plot x y w h) (bar w) (bars x y w h)
  ;; (lane h gap)), the bars being the plot's part under the strips: areas
  ;; filled again, when it is such a list, so that a stream drawn again
  ;; makes none.
  (define (ui-stream-areas! areas s x y w h n rules)
    (let-values ([(px py pw ph bar room) (ui-stream-plot s x y w h n rules)]
                 [(lane-h lane-gap) (ui-stream-lane (ui-stream-strips s))])
      (let ([areas (or areas
                       (list (list 'plot 0 0 0 0) (list 'bar 0)
                             (list 'bars 0 0 0 0) (list 'lane 0 0)))])
        (ui-fill! (cdar areas) px py pw ph)
        (ui-fill! (cdadr areas) bar)
        (ui-fill! (cdaddr areas) px (+ py room) pw (max 0 (- ph room)))
        (ui-fill! (cdr (cadddr areas)) lane-h lane-gap)
        areas)))

  (define (ui-stream-areas s x y w h n rules)
    (ui-stream-areas! #f s x y w h n rules))

  ;; Returns how many moments there are to show: as many bars bar wide as
  ;; fit, or, with no bar, as many as the rows hold.
  (define (ui-stream-count s x y w h newest oldest rules bar)
    (if newest
        (max 0 (min (if bar
                        (let-values ([(px py pw ph b room)
                                      (ui-stream-plot s x y w h 1 rules)])
                          (quotient pw bar))
                        (ui-stream-rows s))
                    (+ 1 (- newest oldest))))
        0))

  ;; Returns (values count areas). With fit? true, every moment goes across
  ;; the width, with bars as narrow as that takes; with fit? 'whole, the bars
  ;; are whole device pixels, so that all are as wide, and the oldest
  ;; moments that do not fit are left out.
  (define (ui-stream-layout s x y w h newest oldest rules bar fit?)
    (ui-stream-layout! #f s x y w h newest oldest rules bar fit?))

  ;; ui-stream-layout, its areas filled into areas (ui-stream-areas!).
  (define (ui-stream-layout! areas s x y w h newest oldest rules bar fit?)
    (let* ([count (ui-stream-count s x y w h newest oldest rules
                                   (and (not fit?) bar))]
           [areas (ui-stream-areas! areas s x y w h count rules)]
           [room (cadddr (assq 'plot areas))])
      (cond
        [(eq? fit? 'whole)
         (let* ([scale (draw-scale)]
                [pixels (exact (floor (* scale room)))]
                [px (max 1 (exact (ceiling (/ pixels (max count 1)))))])
           (ui-fill! (cdadr areas) (/ px scale))
           (values (min count (quotient pixels px)) areas))]
        [fit? (ui-fill! (cdadr areas) (/ room (max count 1)))
              (values count areas)]
        [else (values count areas)])))

  ;; Returns the moment at x, or the nearest of those shown when x is off
  ;; either end.
  (define (ui-stream-seq-at areas x newest count)
    (let ([plot (cdr (assq 'plot areas))] [bw (cadr (assq 'bar areas))])
      (- newest
         (max 0 (min (- count 1)
                     (exact (floor (/ (- (+ (car plot) (caddr plot)) x)
                                      bw))))))))

  ;; rules and top are in the columns' numbers; marked lists the moments
  ;; marked; over, a procedure (over areas count) or #f, draws over the bars
  ;; and under the rules.
  (define-part (ui-draw-stream x y w h flags s areas count newest top rules
                               stack
                               marked over)
    (let*-values
        ([(plot) (cdr (assq 'plot areas))]
         [(px py pw ph) (apply values plot)]
         [(bw) (cadr (assq 'bar areas))]
         [(lane-h lane-gap) (apply values (cdr (assq 'lane areas)))]
         [(strips) (ui-stream-strips s)]
         [(columns) (ui-stream-columns s)])
      (ui-draw-surface x y w h '(well))
      (when newest
        (let each ([ms marked])
          (when (pair? ms)
            (let-values ([(bx bx-w)
                          (ui-bar-chart-bar areas count
                                            (- count 1 (- newest (car ms))))])
              (when (>= bx px)
                (fill-box bx py bx-w ph 'chart-mark)))
            (each (cdr ms)))))
      (when (and newest (ui-stream-buffer s))
        (let ([palette (ui-stream-palette s)] [scale (draw-scale)])
          (let each ([es stack] [k 0])
            (when (pair? es)
              (gpu-buffer-set! palette k (caar es))
              (ui-stream-color! s k (cdar es))
              (each (cdr es) (+ k 1))))
          ;; the strips' colors, one after another
          (let each ([ss strips] [cs '()] [i columns])
            (cond [(pair? cs)
                   (ui-stream-color! s i (car cs))
                   (each ss (cdr cs) (+ i 1))]
                  [(pair? ss) (each (cdr ss) (cdar ss) i)]))
          ;; what changes at each tick goes into the palette, so that the
          ;; paint's call stays the same
          (gpu-buffer-set! palette (ui-stream-info-at s)
                           (modulo newest (ui-stream-rows s)))
          (gpu-buffer-set! palette (+ 1 (ui-stream-info-at s)) count)
          (let ([z (ui-stream-sizes! s scale pw ph bw lane-h lane-gap
                                     (ui-stream-room strips))])
            (fill-shader px py pw ph ui-stream-bars
                         (ui-stream-buffer s) palette (length stack) columns
                         (ui-stream-rows s) (ui-stream-words s)
                         (ui-stream-info-at s)
                         (vector-ref z 7) (vector-ref z 8) top
                         (vector-ref z 9) (vector-ref z 10)
                         (length strips)
                         (vector-ref z 12) (vector-ref z 13) (vector-ref z 14)
                         (vector-ref z 11)))))
      (when over (over areas count))
      (let ([bars (cdr (assq 'bars areas))])
        (ui-draw-bar-chart-rules x (car bars) (cadr bars) (caddr bars)
                                 (cadddr bars) top rules))
      (let each ([ss strips] [ly py])
        (when (pair? ss)
          (when (caar ss)
            (draw-text (+ x 6) (ui-text-y ly 'ui-small) (caar ss) 'text-faint
                       'ui-small))
          (each (cdr ss) (+ ly lane-h))))))

  ;; stack: from the bottom up, (column . color), with the color #f for a
  ;; clear entry that lifts the rest; bar: a bar's least width. opts: 'tip
  ;; (seq), a moment's tooltip or #f; 'on-pick (seq), called on a left press
  ;; and as the press is dragged; 'marked, the moments marked; 'over, as the
  ;; part takes it; 'doc; 'strip-tips, a tooltip for each strip's label;
  ;; 'fit, true to show every moment from oldest to newest across the
  ;; width, ignoring bar, or 'whole to show as many as fit as bars of whole
  ;; pixels (ui-stream-layout). A bar under the pointer is marked too.
  ;; Returns the moment under the pointer, or #f.
  ;; A stream keeps its region's id, its areas (ui-stream-areas!) and what
  ;; its handlers read from one draw to the next, in a vector that is its
  ;; region's item: #((id) areas on-pick newest count tip hover). So a draw
  ;; makes none of them, and its handlers are made once. Its tooltip is
  ;; asked of tip only once it shows, for the moment under the pointer.
  (define (ui-stream ui id s x y w h newest oldest top rules stack bar . opts)
    (let* ([key (ui-id ui id 'areas)]
           [kept (ui-memo ui key #f)])
      (let-values ([(count areas)
                    (ui-stream-layout! (and kept (vector-ref kept 1)) s x y w h
                                       newest oldest rules bar
                                       (plist-ref opts 'fit #f))])
        (let* ([kept (or kept
                         (let ([k (make-vector 7 #f)])
                           (vector-set! k 0 (list id))
                           (ui-memo! ui key k)
                           k))]
               [plot (cdar areas)]
               [under (ui-bar-chart-under ui areas count)]
               [hover (and newest under (< under count)
                           (+ newest (- under count -1)))]
               [tip-of (plist-ref opts 'tip #f)]
               [r (ui-region!* ui (vector-ref kept 0) (car plot) (cadr plot)
                               (caddr plot) (cadddr plot) ui-stream-on #f
                               (and hover tip-of ui-stream-tip) #f #f
                               (plist-ref opts 'doc '((L . "Select")))
                               (and newest (> count 0) ui-stream-follow))])
          (vector-set! kept 1 areas)
          (vector-set! kept 2 (plist-ref opts 'on-pick #f))
          (vector-set! kept 3 newest)
          (vector-set! kept 4 count)
          (vector-set! kept 5 tip-of)
          (vector-set! kept 6 hover)
          (ui-region-item-set! r kept)
          (let-values ([(lane-h lane-gap)
                        (ui-stream-lane (ui-stream-strips s))])
            (let each ([tips (plist-ref opts 'strip-tips '())] [i 0])
              (when (pair? tips)
                (ui-region!* ui (ui-id ui id 'strip i) x
                             (+ (cadr plot) (* i lane-h)) (- (car plot) x)
                             lane-h #f #f (car tips) #f #f '() #f)
                (each (cdr tips) (+ i 1)))))
          (ui-draw-stream x y w h '() s areas count newest top rules stack
                          (let ([marked (plist-ref opts 'marked '())])
                            (if hover (cons hover marked) marked))
                          (plist-ref opts 'over #f))
          hover))))

  ;; A stream's handler, follow and tooltip, made once: they read its
  ;; region's item.
  (define (ui-stream-on ev r)
    (let ([k (ui-region-item r)])
      (ui-stream-event ev (vector-ref k 2) (vector-ref k 1) (vector-ref k 3)
                       (vector-ref k 4))))
  (define (ui-stream-follow mx my r)
    (let ([k (ui-region-item r)])
      (ui-stream-seq-at (vector-ref k 1) mx (vector-ref k 3) (vector-ref k 4))))
  (define (ui-stream-tip k)
    (let ([tip-of (vector-ref k 5)] [hover (vector-ref k 6)])
      (and tip-of hover (tip-of hover))))

  ;; What a stream does with an event: a left press, and a drag on from it,
  ;; picks the moment under the pointer.
  (define (ui-stream-event ev on-pick areas newest count)
    (and on-pick newest (> count 0)
         (case (car ev)
           [(press drag)
            (and (or (eq? (car ev) 'drag) (eq? (list-ref ev 3) 'left))
                 (begin
                   (on-pick (ui-stream-seq-at areas (cadr ev) newest count))
                   #t))]
           [else #f])))

  ;; Returns values, oldest first, as points ((x . y) ...) across x y w h,
  ;; scaled so that top reaches the box's top (1 pixel clear of the top and
  ;; of the bottom).
  (define (ui-chart-points x y w h values top)
    (let ([n (length values)])
      (map (lambda (v i)
             (cons (+ x (* w (/ i (max 1 (- n 1)))))
                   (- (+ y h) 1 (* (- h 2) (if (> top 0) (/ (min v top) top)
                                               0)))))
           values (iota n))))

  ;; values, oldest first, as a line scaled to their largest; with the flag
  ;; selected (its row is selected), in chart-share.
  (define-part (ui-draw-sparkline x y w h flags values)
    (when (> (length values) 1)
      (with-translation (x y)
        (draw-polyline (ui-sparkline-points values w h)
                       (if (memq 'selected flags) 'chart-share 'text-dim) 1))))

  ;; Returns a sparkline's points from (0, 0), in flonums, kept by its
  ;; values with the size they were made for, so that a sparkline drawn
  ;; again computes and allocates nothing.
  (define (ui-sparkline-points values w h)
    (let ([kept (eq-hashtable-ref ui-sparklines values #f)])
      (if (and kept (eqv? (vector-ref kept 0) w) (eqv? (vector-ref kept 1) h))
          (vector-ref kept 2)
          (let ([points (map (lambda (p) (cons (inexact (car p))
                                               (inexact (cdr p))))
                             (ui-chart-points 0 0 w h values
                                              (apply max 0 values)))])
            (eq-hashtable-set! ui-sparklines values (vector w h points))
            points))))

  ;; What ui-sparkline-points made, by the values: a cache.
  (define ui-sparklines (make-weak-eq-hashtable))

  ;; series: ((color value ...) ...), each oldest first over one span and
  ;; scaled to its own largest value, drawn in a well.
  (define-part (ui-draw-line-chart x y w h flags series)
    (ui-draw-surface x y w h '(well))
    (for-each (lambda (s)
                (when (> (length (cdr s)) 1)
                  (draw-polyline (ui-chart-points (+ x 4) (+ y 4) (- w 8)
                                                  (- h 8)
                                                  (cdr s)
                                                  (apply max 0 (cdr s)))
                                 (car s) 1)))
              series))

  ;; A legend in a row: keys are ((color . label) ...), each drawn as a
  ;; swatch and its label, as many as fit in w.
  (define-part (ui-draw-legend x y w h flags keys)
    (let ([lh (font-line-height 'ui-small)] [end (+ x w)])
      (ui-with-centered (kx ky) (x y 0 h 0 lh)
        (let each ([ks keys] [lx kx])
          (if (null? ks)
              lx
              (let ([kw (ui-legend-key-width (cdar ks))])
                (if (> (+ lx kw) end)
                    (each (cdr ks) lx)
                    (begin
                      (fill-box lx (+ ky 2) (- lh 4) (- lh 4) (caar ks))
                      (draw-text (+ lx lh) (ui-text-y ky 'ui-small) (cdar ks)
                                 'text-dim 'ui-small)
                      (each (cdr ks) (+ lx kw 12))))))))))

  (define (ui-legend-key-width label)
    (+ (font-line-height 'ui-small) 4 (text-width label 'ui-small)))

  ;; Returns (values w h) for all of its keys in a row.
  (define-part (ui-legend-size keys)
    (values (+ (fold-left (lambda (sum k) (+ sum (ui-legend-key-width (cdr k))))
                          0 keys)
               (* 12 (max 0 (- (length keys) 1))))
            (font-line-height 'ui-small))))
