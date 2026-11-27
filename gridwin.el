;;; gridwin.el --- Balanced grid and master window layouts, tiling-WM style  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "27.1"))
;; Keywords: frames, convenience

;;; Commentary:

;; Rearranges all windows of a frame using both horizontal and vertical
;; space, instead of stacking N narrow windows side by side.
;;
;; Layouts:
;;
;;   grid    Balanced grid.  Tries every rows x columns combination
;;           (with rows/columns of different sizes when N does not make
;;           a perfect grid) and picks the one whose cells are closest
;;           to the aspect ratio `gridwin-aspect-ratio'.  8 windows on a
;;           16:9 monitor become 2 rows x 4 columns.
;;
;;   bsp     Recursive binary partition: cuts the rectangle in half
;;           along its longer side, then cuts each half, and so on.
;;           Each part gets an area proportional to the number of
;;           windows it will hold.
;;
;;   master  One large main window in the top-left corner and the others
;;           in an "L" along the right edge and the bottom edge.
;;
;; The windows form a ring: in the master layout, the order is the main
;; window, then the right column from top to bottom, then the bottom
;; strip from right to left.  `gridwin-cycle' rotates the buffers along
;; this ring, so that the next buffer goes to the main window, like the
;; "rotate" of a tiling window manager.
;;
;; Main commands:
;;
;;   `gridwin-arrange'         balanced grid   (C-u asks for the frame)
;;   `gridwin-master'          master layout   (C-u asks for the frame)
;;   `gridwin-toggle-layout'   switch between the two
;;   `gridwin-cycle'           next buffer goes to the main window
;;   `gridwin-cycle-backward'  same, in the opposite direction
;;   `gridwin-promote'         swap the selected window with the main one
;;   `gridwin-focus-next'      move focus along the ring (buffers stay)
;;   `gridwin-master-grow'     grow/shrink the main window
;;   `gridwin-new-window'      add a window and redo the layout
;;   `gridwin-delete-window'   remove the selected window and redo the layout
;;
;; Installation:
;;
;;   (require 'gridwin)
;;   (keymap-global-set "C-c w" gridwin-command-map) ; Emacs 29+
;;   ;; or: (global-set-key (kbd "C-c w") gridwin-command-map)
;;   (repeat-mode 1)   ; optional: C-c w n n n ... to cycle
;;
;; Keys in `gridwin-command-map' (with `repeat-mode', the ones on the
;; second line keep working without the prefix):
;;
;;   g grid       m master      SPC toggle    c new window    x delete
;;   n/p cycle    j/k focus     RET promote   l/h grow/shrink the main window
;;
;; Side windows (`display-buffer-in-side-window') stay where they are;
;; only the main area of the frame is rearranged.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

;;;; Options

(defgroup gridwin nil
  "Balanced grid and master window layouts."
  :group 'windows
  :prefix "gridwin-")

(defcustom gridwin-aspect-ratio 1.0
  "Ideal aspect ratio (width / height) of each window, in visual units.
1.0 aims for \"square\" windows on screen.  Larger values, such as 1.6,
favor wider windows (good for code with long lines)."
  :type 'number)

(defcustom gridwin-uniformity-weight 1.0
  "Weight given to windows of similar sizes when choosing the layout.
0 considers only the aspect ratio of each window; larger values prefer
regular grids (for example 3x4 for 12 windows) and, in the master
layout, small windows of equal sizes on both edges."
  :type 'number)

(defcustom gridwin-balanced-layout 'grid
  "Algorithm used by `gridwin-arrange'.
`grid' builds aligned rows and columns; `bsp' makes recursive binary
partitions, always cutting the longer side."
  :type '(choice (const :tag "Aligned grid" grid)
                 (const :tag "Recursive binary partition" bsp)))

(defcustom gridwin-master-fraction 0.6
  "Fraction of the frame width and height taken by the main window."
  :type 'number)

(defcustom gridwin-master-step 0.05
  "How much `gridwin-master-grow'/`gridwin-master-shrink' change the fraction."
  :type 'number)

(defcustom gridwin-tty-char-ratio 2.0
  "Approximate height / width of a character cell in a terminal.
On terminal frames a \"pixel\" is a character, which is usually twice
as tall as it is wide; this factor corrects the proportions."
  :type 'number)

;;;; Window state

(cl-defstruct (gridwin--state (:constructor gridwin--state-make)
                              (:copier nil))
  "What a window shows, so it can be recreated elsewhere."
  buffer start point hscroll vscroll dedicated prev next)

(defun gridwin--copy-buffer-history (entries)
  "Copy ENTRIES (`window-prev-buffers' format) with fresh markers."
  (delq nil
        (mapcar (lambda (e)
                  (when (buffer-live-p (nth 0 e))
                    (list (nth 0 e)
                          (copy-marker (nth 1 e))
                          (copy-marker (nth 2 e)))))
                entries)))

(defun gridwin--capture (window)
  "Capture the state of WINDOW."
  (gridwin--state-make
   :buffer (window-buffer window)
   :start (window-start window)
   :point (window-point window)
   :hscroll (window-hscroll window)
   :vscroll (window-vscroll window t)
   :dedicated (window-dedicated-p window)
   :prev (gridwin--copy-buffer-history (window-prev-buffers window))
   :next (cl-remove-if-not #'buffer-live-p (window-next-buffers window))))

(defun gridwin--apply (state window)
  "Make WINDOW show what STATE describes."
  (set-window-dedicated-p window nil)
  (set-window-buffer window (gridwin--state-buffer state))
  (when-let* ((start (gridwin--state-start state)))
    ;; NOFORCE: if point does not fit from here (the window may have
    ;; shrunk), redisplay picks another start.
    (set-window-start window start t))
  (when-let* ((point (gridwin--state-point state)))
    (set-window-point window point))
  (set-window-hscroll window (or (gridwin--state-hscroll state) 0))
  (when-let* ((vscroll (gridwin--state-vscroll state)))
    (set-window-vscroll window vscroll t))
  ;; After `set-window-buffer', which touches the history.
  (set-window-prev-buffers window (gridwin--state-prev state))
  (set-window-next-buffers window (gridwin--state-next state))
  (set-window-dedicated-p window (gridwin--state-dedicated state)))

;;;; Layout specification
;;
;; A SPEC is:
;;   - an integer I: a leaf window, which will receive the I-th state;
;;   - (:columns (WEIGHT . SPEC) ...): children side by side;
;;   - (:rows (WEIGHT . SPEC) ...): children stacked.
;; The size of each child is proportional to its WEIGHT.

(defun gridwin--strip (direction indices)
  "SPEC of a DIRECTION strip with leaves INDICES of equal weights."
  (cons direction (mapcar (lambda (i) (cons 1 i)) indices)))

(defun gridwin--normalize (spec)
  "Simplify SPEC.
Nodes with a single child become that child, and nested nodes in the
same direction are flattened (with weights rescaled), so that each
combination of Emacs windows corresponds to one node."
  (if (integerp spec)
      spec
    (let* ((direction (car spec))
           (kids
            (mapcan
             (lambda (kid)
               (let ((sub (gridwin--normalize (cdr kid))))
                 (if (and (consp sub) (eq (car sub) direction))
                     (let ((total (apply #'+ (mapcar #'car (cdr sub)))))
                       (mapcar (lambda (k)
                                 (cons (* (car kid) (/ (float (car k)) total))
                                       (cdr k)))
                               (cdr sub)))
                   (list (cons (car kid) sub)))))
             (cdr spec))))
      (if (cdr kids)
          (cons direction kids)
        (cdr (car kids))))))

(defun gridwin--cells (spec width height)
  "Leaves of SPEC in a WIDTH x HEIGHT rectangle, as (INDEX W H)."
  (if (integerp spec)
      (list (list spec width height))
    (let ((columns (eq (car spec) :columns))
          (total (float (apply #'+ (mapcar #'car (cdr spec))))))
      (mapcan (lambda (kid)
                (let ((f (/ (car kid) total)))
                  (gridwin--cells (cdr kid)
                                  (if columns (* width f) width)
                                  (if columns height (* height f)))))
              (cdr spec)))))

(defun gridwin--score (spec width height min-width min-height &optional free)
  "Score of SPEC in a WIDTH x HEIGHT rectangle (lower is better).
Sums two terms:
- the mean deviation of each window's aspect ratio from
  `gridwin-aspect-ratio', measured as |log(ratio / ideal)|, so that
  \"2x too wide\" and \"2x too tall\" weigh the same;
- `gridwin-uniformity-weight' times the mean deviation of log(area),
  so that windows look alike.  Leaves whose indices are in FREE (the
  main window) are left out of this term.
Returns nil if any window would be smaller than MIN-WIDTH x MIN-HEIGHT."
  (let ((cells (gridwin--cells spec width height)))
    (unless (cl-some (lambda (c) (or (< (nth 1 c) min-width)
                                     (< (nth 2 c) min-height)))
                     cells)
      (let* ((shape (cl-loop for (_ w h) in cells
                             sum (abs (log (/ w h gridwin-aspect-ratio)))))
             (areas (cl-loop for (i w h) in cells
                             unless (memq i free) collect (log (* w h))))
             (count (max 1 (length areas)))
             (mean (/ (apply #'+ areas) count))
             (spread (cl-loop for a in areas sum (abs (- a mean)))))
        (+ (/ shape (length cells))
           (* gridwin-uniformity-weight (/ spread count)))))))

(defun gridwin--best (candidates width height min-width min-height
                                 &optional free)
  "The SPEC in CANDIDATES with the lowest `gridwin--score'.
WIDTH, HEIGHT, MIN-WIDTH, MIN-HEIGHT and FREE are passed on to it."
  (let (best best-score)
    (dolist (spec candidates)
      (let ((score (gridwin--score spec width height min-width min-height
                                   free)))
        (when (and score (or (null best-score) (< score best-score)))
          (setq best spec best-score score))))
    (or best
        (user-error "gridwin: not enough room for that many windows"))))

(defun gridwin--distribute (n k)
  "Split N windows into K strips as evenly as possible.
Strips that get one extra window come last, so that the first windows
(the ones in the top-left corner) end up larger."
  (let ((base (/ n k)) (extra (% n k)))
    (cl-loop for i below k
             collect (if (< i (- k extra)) base (1+ base)))))

(defun gridwin--grid-candidates (n width height min-width min-height)
  "Grids for N windows in WIDTH x HEIGHT: K strips of rows or columns.
Skips right away those that would leave windows smaller than
MIN-WIDTH x MIN-HEIGHT."
  (cl-loop
   for major in '(:rows :columns)
   for minor = (if (eq major :rows) :columns :rows)
   for across = (if (eq major :rows) height width)
   for along = (if (eq major :rows) width height)
   for min-across = (if (eq major :rows) min-height min-width)
   for min-along = (if (eq major :rows) min-width min-height)
   append
   (cl-loop for k from 1 to n
            while (>= (/ across k) min-across)
            when (>= (/ along (ceiling n k)) min-along)
            collect
            (let ((next 0))
              (cons major
                    (mapcar (lambda (count)
                              (prog1 (cons 1 (gridwin--strip
                                              minor
                                              (number-sequence
                                               next (+ next count -1))))
                                (setq next (+ next count))))
                            (gridwin--distribute n k)))))))

(defun gridwin--bsp (n width height &optional offset)
  "Recursive binary partition SPEC for N windows in WIDTH x HEIGHT.
OFFSET is the index of the first leaf."
  (let ((offset (or offset 0)))
    (if (= n 1)
        offset
      (let* ((n1 (/ n 2))
             (n2 (- n n1))
             (f (/ n1 (float n)))
             (columns (> (/ width height) gridwin-aspect-ratio)))
        (if columns
            (list :columns
                  (cons n1 (gridwin--bsp n1 (* width f) height offset))
                  (cons n2 (gridwin--bsp n2 (* width (- 1 f)) height
                                         (+ offset n1))))
          (list :rows
                (cons n1 (gridwin--bsp n1 width (* height f) offset))
                (cons n2 (gridwin--bsp n2 width (* height (- 1 f))
                                       (+ offset n1)))))))))

(defun gridwin--master-candidates (n fraction)
  "Master layouts for N windows with the main one taking FRACTION.
The main window is leaf 0.  The others are split between a column on
the right (indices 1..KR, top to bottom) and a strip at the bottom,
with the following indices from right to left, forming a continuous
ring around the main window.  The bottom-right corner can belong to
the column or to the strip; both cases are candidates.
With three or more windows besides the main one, both edges are
always used, forming the L."
  (if (= n 1)
      (list 0)
    (let ((f fraction) (g (- 1 fraction))
          (both (>= n 4)))
      (cl-loop
       for kr from (if both 1 0) to (if both (- n 2) (1- n))
       for kb = (- n 1 kr)
       for right = (gridwin--strip :rows (number-sequence 1 kr))
       for bottom = (gridwin--strip :columns
                                    (reverse (number-sequence (1+ kr) (1- n))))
       append
       (cond
        ((= kb 0) (list `(:columns (,f . 0) (,g . ,right))))
        ((= kr 0) (list `(:rows (,f . 0) (,g . ,bottom))))
        (t (list
            ;; Right column with the full height.
            `(:columns (,f . (:rows (,f . 0) (,g . ,bottom)))
                       (,g . ,right))
            ;; Bottom strip with the full width.
            `(:rows (,f . (:columns (,f . 0) (,g . ,right)))
                    (,g . ,bottom)))))))))

;;;; Assembling the windows

(defun gridwin--realize (window spec &optional isolate)
  "Split WINDOW according to SPEC and return an alist (INDEX . WINDOW).
With ISOLATE, the first split creates a new combination, separate from
the siblings of WINDOW (for example, side windows)."
  (if (integerp spec)
      (list (cons spec window))
    (let* ((horizontal (eq (car spec) :columns))
           (side (if horizontal 'right 'below))
           (kids (cdr spec))
           (remaining (float (apply #'+ (mapcar #'car kids))))
           (current window)
           pairs)
      ;; First all the splits of this level, so that the children end
      ;; up in a single combination; then the recursion.
      (while (cdr kids)
        (let* ((weight (caar kids))
               (size (round (* (window-size current horizontal t)
                               (/ weight remaining))))
               (new (let ((window-combination-limit
                           (and isolate (null pairs))))
                      (split-window current size side t))))
          (push (cons current (cdar kids)) pairs)
          (setq current new
                remaining (- remaining weight)
                kids (cdr kids))))
      (push (cons current (cdar kids)) pairs)
      (mapcan (lambda (p) (gridwin--realize (car p) (cdr p)))
              (nreverse pairs)))))

(defun gridwin--visual-size (window)
  "Size of WINDOW as (WIDTH . HEIGHT) in visual units."
  (let ((ratio (if (display-graphic-p (window-frame window))
                   1.0
                 gridwin-tty-char-ratio)))
    (cons (float (window-pixel-width window))
          (* ratio (window-pixel-height window)))))

(defun gridwin--spec (layout n area sample)
  "SPEC for LAYOUT with N windows in the window AREA.
SAMPLE is a live window used to estimate the minimum size."
  (let* ((size (gridwin--visual-size area))
         (w (car size)) (h (cdr size))
         (ratio (/ h (window-pixel-height area)))
         (min-w (window-min-size sample t nil t))
         (min-h (* ratio (window-min-size sample nil nil t))))
    (when (> n (* (floor w min-w) (floor h min-h)))
      (user-error "gridwin: not enough room for %d windows in this frame" n))
    (pcase layout
      ('grid (gridwin--best (gridwin--grid-candidates n w h min-w min-h)
                            w h min-w min-h))
      ('bsp (gridwin--best (list (gridwin--bsp n w h)) w h min-w min-h))
      ('master (gridwin--best
                (gridwin--master-candidates
                 n (gridwin--master-fraction (window-frame area)))
                w h min-w min-h '(0)))
      (_ (error "gridwin: unknown layout: %S" layout)))))

(defun gridwin--select (frame window)
  "Select WINDOW in FRAME, without stealing focus unless FRAME is current."
  (if (eq frame (selected-frame))
      (select-window window)
    (set-frame-selected-window frame window)))

(defun gridwin--layout (frame states layout &optional select)
  "Recreate the main area of FRAME with one window for each of STATES.
LAYOUT is `grid', `bsp' or `master'.  SELECT is the index of the state
whose window ends up selected.  If anything goes wrong, the previous
configuration is restored.  Returns the new windows, in ring order."
  (let* ((windows (gridwin--windows frame))
         (first (car windows))
         (main (window-main-window frame))
         (config (current-window-configuration frame))
         (scratch (get-buffer-create " *gridwin*"))
         (n (length states))
         ring)
    (unwind-protect
        (condition-case err
            (let ((ignore-window-parameters t)
                  (window-combination-resize nil)
                  (window-combination-limit nil))
              ;; A neutral buffer while splitting, so that nothing like
              ;; `window-size-fixed' gets in the way.
              (set-window-dedicated-p first nil)
              (set-window-buffer first scratch)
              (set-window-parameter first 'window-preserved-size nil)
              (set-window-parameter first 'window-atom nil)
              (let ((spec (gridwin--normalize
                           (gridwin--spec layout n main first))))
                (unless (eq first main)
                  (delete-other-windows-internal first main))
                (let ((placed (gridwin--realize first spec t)))
                  (setq ring (mapcar (lambda (i) (cdr (assq i placed)))
                                     (number-sequence 0 (1- n))))))
              (cl-loop for state in states
                       for window in ring
                       for i from 0
                       do (gridwin--apply state window)
                          (set-window-parameter window 'gridwin-index i))
              (set-frame-parameter frame 'gridwin-layout layout)
              (gridwin--select frame (nth (min (or select 0) (1- n)) ring)))
          (error
           (set-window-configuration config (not (eq frame (selected-frame))))
           (if (eq (car err) 'user-error)
               (signal (car err) (cdr err))
             (user-error "gridwin: could not build the layout: %s"
                         (error-message-string err)))))
      (kill-buffer scratch))
    ring))

;;;; The window ring

(defun gridwin--windows (frame)
  "Live windows of the main area of FRAME (excluding side windows)."
  (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                (window-list frame 'nomini (frame-first-window frame))))

(defun gridwin--ring (frame)
  "Windows of the main area of FRAME in ring order.
The order comes from the index recorded by the last layout.  A window
with no index (created later, with \\[split-window-below] for example)
goes right after the window that precedes it in Emacs order, which is
the window it was split from."
  (let ((key -1.0) (seq 0) keyed)
    (dolist (w (gridwin--windows frame))
      (let ((index (window-parameter w 'gridwin-index)))
        (setq key (if (integerp index) (float index) (+ key 0.001)))
        (push (list key (cl-incf seq) w) keyed)))
    (mapcar #'cl-third
            (sort keyed (lambda (a b)
                          (or (< (car a) (car b))
                              (and (= (car a) (car b))
                                   (< (cadr a) (cadr b)))))))))

(defun gridwin--master-fraction (frame)
  "Fraction of the main window in FRAME."
  (or (frame-parameter frame 'gridwin-master-fraction)
      gridwin-master-fraction))

(defun gridwin--current-layout (frame)
  "Last layout applied in FRAME, or `gridwin-balanced-layout'."
  (or (frame-parameter frame 'gridwin-layout) gridwin-balanced-layout))

(defun gridwin--relayout (frame layout &optional states select)
  "Apply LAYOUT in FRAME.
Without STATES, uses the current windows in ring order and keeps the selection."
  (let* ((frame (window-normalize-frame frame))
         (ring (gridwin--ring frame)))
    (gridwin--layout frame
                     (or states (mapcar #'gridwin--capture ring))
                     layout
                     (or select
                         (cl-position (frame-selected-window frame) ring)
                         0))))

(defun gridwin--read-frame (ask)
  "Return the current frame, or ask which one if ASK is non-nil."
  (if (not ask)
      (selected-frame)
    (let* ((frames (cl-remove-if (lambda (f) (or (not (frame-visible-p f))
                                                 (frame-parent f)))
                                 (frame-list)))
           (i 0)
           (alist (mapcar (lambda (f)
                            (cl-incf i)
                            (cons (format "%d: %s  (%d windows)" i
                                          (frame-parameter f 'name)
                                          (length (gridwin--windows f)))
                                  f))
                          frames)))
      (cdr (assoc (completing-read "Frame: " alist nil t) alist)))))

(defun gridwin--ring-or-error ()
  "The ring of the current frame and the position of the selected window in it."
  (let* ((ring (gridwin--ring (selected-frame)))
         (pos (cl-position (selected-window) ring)))
    (unless pos
      (user-error "gridwin: the selected window is not part of the layout"))
    (cons ring pos)))

;;;; Commands

;;;###autoload
(defun gridwin-arrange (&optional frame)
  "Rearrange the windows of FRAME into a balanced grid.
Uses the algorithm of `gridwin-balanced-layout'.  With \\[universal-argument],
asks which frame."
  (interactive (list (gridwin--read-frame current-prefix-arg)))
  (gridwin--relayout frame gridwin-balanced-layout))

;;;###autoload
(defun gridwin-master (&optional frame)
  "Rearrange FRAME with one large main window in the top-left corner.
The others go in an L along the right and bottom edges.  The main
window is the first one in the ring.  With \\[universal-argument], asks
which frame."
  (interactive (list (gridwin--read-frame current-prefix-arg)))
  (gridwin--relayout frame 'master))

;;;###autoload
(defun gridwin-toggle-layout (&optional frame)
  "Switch FRAME between the master layout and the balanced grid."
  (interactive (list (gridwin--read-frame current-prefix-arg)))
  (let ((frame (window-normalize-frame frame)))
    (gridwin--relayout frame
                       (if (eq (frame-parameter frame 'gridwin-layout) 'master)
                           gridwin-balanced-layout
                         'master))))

;;;###autoload
(defun gridwin-cycle (&optional n)
  "Rotate the buffers along the ring: the next one goes to the main window.
The buffer that was in the main window goes to the last ring position.
The main window ends up selected.  With N, rotates N positions;
negative N rotates in the opposite direction."
  (interactive "p")
  (let* ((ring (gridwin--ring (selected-frame)))
         (len (length ring)))
    (when (> len 1)
      (let ((states (mapcar #'gridwin--capture ring))
            (k (mod (or n 1) len)))
        (cl-loop for window in ring
                 for i from 0
                 do (gridwin--apply (nth (mod (+ i k) len) states) window))))
    (select-window (car ring))))

;;;###autoload
(defun gridwin-cycle-backward (&optional n)
  "Like `gridwin-cycle' with N, in the opposite direction.
The last buffer of the ring goes to the main window."
  (interactive "p")
  (gridwin-cycle (- (or n 1))))

;;;###autoload
(defun gridwin-promote ()
  "Swap the buffer of the selected window with the one in the main window.
If the selected window is already the main one, swaps with the second
in the ring.  Then selects the main window."
  (interactive)
  (pcase-let ((`(,ring . ,pos) (gridwin--ring-or-error)))
    (when (cdr ring)
      (let* ((a (nth pos ring))
             (b (nth (if (= pos 0) 1 0) ring))
             (sa (gridwin--capture a))
             (sb (gridwin--capture b)))
        (gridwin--apply sb a)
        (gridwin--apply sa b)))
    (select-window (car ring))))

;;;###autoload
(defun gridwin-focus-next (&optional n)
  "Select the window N positions ahead in the ring, leaving buffers alone."
  (interactive "p")
  (let* ((ring (gridwin--ring (selected-frame)))
         (pos (or (cl-position (selected-window) ring) 0)))
    (select-window (nth (mod (+ pos (or n 1)) (length ring)) ring))))

;;;###autoload
(defun gridwin-focus-previous (&optional n)
  "Select the window N positions back in the ring."
  (interactive "p")
  (gridwin-focus-next (- (or n 1))))

;;;###autoload
(defun gridwin-master-grow (&optional n)
  "Grow the main window by N steps of `gridwin-master-step'.
Applies the master layout if it is not active yet."
  (interactive "p")
  (let* ((frame (selected-frame))
         (old (gridwin--master-fraction frame))
         (new (min 0.9 (max 0.1 (+ old (* (or n 1) gridwin-master-step))))))
    (set-frame-parameter frame 'gridwin-master-fraction new)
    (condition-case err
        (gridwin--relayout frame 'master)
      (user-error
       (set-frame-parameter frame 'gridwin-master-fraction old)
       (signal (car err) (cdr err))))
    (message "Main window: %d%%" (round (* 100 new)))))

;;;###autoload
(defun gridwin-master-shrink (&optional n)
  "Shrink the main window by N steps of `gridwin-master-step'."
  (interactive "p")
  (gridwin-master-grow (- (or n 1))))

;;;###autoload
(defun gridwin-new-window (&optional buffer)
  "Add a window right after the selected one and redo the layout.
The new window shows BUFFER, or interactively `other-buffer', and ends up
selected."
  (interactive)
  (let* ((frame (selected-frame))
         (ring (gridwin--ring frame))
         (pos (or (cl-position (selected-window) ring) (1- (length ring))))
         (states (mapcar #'gridwin--capture ring))
         (new (gridwin--state-make
               :buffer (or buffer (other-buffer (window-buffer) nil frame)))))
    (gridwin--layout frame
                     (append (cl-subseq states 0 (1+ pos))
                             (list new)
                             (nthcdr (1+ pos) states))
                     (gridwin--current-layout frame)
                     (1+ pos))))

;;;###autoload
(defun gridwin-delete-window ()
  "Remove the selected window and redo the layout with the remaining ones."
  (interactive)
  (pcase-let* ((`(,ring . ,pos) (gridwin--ring-or-error))
               (frame (selected-frame)))
    (unless (cdr ring)
      (user-error "gridwin: only one window left"))
    (let ((states (mapcar #'gridwin--capture ring)))
      (gridwin--layout frame
                       (append (cl-subseq states 0 pos) (nthcdr (1+ pos) states))
                       (gridwin--current-layout frame)
                       (min pos (- (length ring) 2))))))

;;;; Keys

(defvar gridwin-repeat-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'gridwin-cycle)
    (define-key map (kbd "p") #'gridwin-cycle-backward)
    (define-key map (kbd "j") #'gridwin-focus-next)
    (define-key map (kbd "k") #'gridwin-focus-previous)
    (define-key map (kbd "RET") #'gridwin-promote)
    (define-key map (kbd "l") #'gridwin-master-grow)
    (define-key map (kbd "h") #'gridwin-master-shrink)
    map)
  "Keys that keep working after a gridwin command.
Requires `repeat-mode'.")

(dolist (cmd '(gridwin-cycle gridwin-cycle-backward
               gridwin-focus-next gridwin-focus-previous
               gridwin-promote gridwin-master-grow gridwin-master-shrink))
  (put cmd 'repeat-map 'gridwin-repeat-map))

(defvar gridwin-command-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map gridwin-repeat-map)
    (define-key map (kbd "g") #'gridwin-arrange)
    (define-key map (kbd "m") #'gridwin-master)
    (define-key map (kbd "SPC") #'gridwin-toggle-layout)
    (define-key map (kbd "c") #'gridwin-new-window)
    (define-key map (kbd "x") #'gridwin-delete-window)
    map)
  "Gridwin prefix map.  Bind it to a key, for example C-c w.")

(provide 'gridwin)
;;; gridwin.el ends here
