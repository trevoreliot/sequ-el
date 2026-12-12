;;; sequ-el-results.el --- Custom propertized results grid & history ring -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; High-performance custom propertized results grid (`sequ-el-results-mode')
;; with typed buffer-local data storage, frozen column header + status banner
;; in `header-line-format', and a per-SQL-buffer 5-query rolling history ring
;; (`ring.el') with soft memory-budget eviction.

;;; Code:

(require 'cl-lib)
(require 'ring)
(require 'sequ-el-rpc)

;; Optional Evil declarations for warning-free byte-compilation.
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function sequ-el-record-view-row "sequ-el-record" ())
(declare-function sequ-el-record-view-cell "sequ-el-record" ())
(declare-function sequ-el-record-profile-column "sequ-el-record" (&optional server-side no-pop))
(declare-function sequ-el-export "sequ-el" (&optional fmt scope path delimiter))
(autoload 'sequ-el-record-view-row "sequ-el-record" nil t)
(autoload 'sequ-el-record-view-cell "sequ-el-record" nil t)
(autoload 'sequ-el-record-profile-column "sequ-el-record" nil t)
(autoload 'sequ-el-export "sequ-el" nil t)

(defgroup sequ-el-results nil
  "Results grid and history settings for sequ-el."
  :group 'sequ-el
  :prefix "sequ-el-")

(defcustom sequ-el-history-size 5
  "Number of historical query results retained per SQL buffer."
  :type 'integer
  :group 'sequ-el-results)

(defcustom sequ-el-history-max-bytes (* 15 1024 1024)
  "Soft memory budget in bytes for retained rows in each buffer's history ring.
When exceeded, row payloads are evicted from the oldest history slots first
while preserving SQL text and execution metadata."
  :type 'integer
  :group 'sequ-el-results)

(defcustom sequ-el-results-max-col-width 48
  "Maximum rendered character width for a single column in the results grid."
  :type 'integer
  :group 'sequ-el-results)

(defcustom sequ-el-results-column-separator " | "
  "Separator string rendered between adjacent columns in the results grid."
  :type 'string
  :group 'sequ-el-results)

(defcustom sequ-el-results-display-buffer-action
  '((display-buffer-reuse-window display-buffer-below-selected)
    (window-height . 0.35))
  "Action alist passed to `display-buffer' when showing a results buffer."
  :type 'sexp
  :group 'sequ-el-results)

;;; Faces

(defface sequ-el-results-header-face
  '((t :inherit bold))
  "Face for frozen column headers in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-separator-face
  '((t :inherit shadow))
  "Face for column separators in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-null-face
  '((t :inherit (shadow italic)))
  "Face for SQL NULL cells in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-number-face
  '((t :inherit font-lock-constant-face))
  "Face for numeric cells (int, float, decimal) in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-string-face
  '((t :inherit default))
  "Face for string cells in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-date-face
  '((t :inherit font-lock-type-face))
  "Face for date and datetime cells in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-bool-face
  '((t :inherit font-lock-keyword-face))
  "Face for boolean cells in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-json-face
  '((t :inherit font-lock-string-face))
  "Face for JSON cells in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-binary-face
  '((t :inherit shadow))
  "Face for binary preview cells in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-status-face
  '((t :inherit font-lock-comment-face))
  "Face for the status banner in `sequ-el-results-mode'."
  :group 'sequ-el-results)

(defface sequ-el-results-evicted-face
  '((t :inherit warning))
  "Face for evicted history slot notices in `sequ-el-results-mode'."
  :group 'sequ-el-results)

;;; Buffer-Local State (Typed Data Model)

(defvar-local sequ-el--columns nil
  "Vector of column metadata plists for the currently displayed query result.")

(defvar-local sequ-el--rows nil
  "Vector of row vectors containing raw typed values for the current result.")

(defvar-local sequ-el--sort-state nil
  "Current client-side sort state: nil or (COL-IDX . asc|desc).")

(defvar-local sequ-el--filter-term nil
  "Current live preview filter string, or nil when unfiltered.")

(defvar-local sequ-el--history-ring nil
  "Per-SQL-buffer `ring.el' history ring storing up to `sequ-el-history-size'.")

(defvar-local sequ-el--history-index 0
  "Current index into `sequ-el--history-ring' (0 is newest).")

(defvar-local sequ-el-results--source-buffer nil
  "SQL source buffer associated with this results buffer.")

(defvar-local sequ-el-results--col-widths nil
  "Vector of computed character widths for the currently rendered columns.")

(defvar-local sequ-el-results--visible-row-indices nil
  "Vector mapping displayed row index to original index in `sequ-el--rows'.")

(defvar-local sequ-el-results--rendered-header ""
  "Pre-rendered frozen column header string aligned with the grid body.")

(defvar-local sequ-el-results--status-prefix nil
  "Optional status/spinner prefix shown in `header-line-format' (M1.4).")

(defvar-local sequ-el--results-buffer nil
  "Buffer-local pointer from a SQL buffer to its dedicated results buffer.")
(put 'sequ-el--results-buffer 'permanent-local t)

;;; Data Model Helpers

(defun sequ-el-results--ensure-vector (seq)
  "Return SEQ as a vector without copying if it is already a vector."
  (cond
   ((vectorp seq) seq)
   ((null seq) [])
   (t (vconcat seq))))

(defun sequ-el-results--numeric-kind-p (kind)
  "Return non-nil if column KIND should be right-aligned as a number."
  (member kind '("int" "float" "decimal")))

(defun sequ-el-results--face-for-kind (kind)
  "Return the display face symbol for column KIND."
  (pcase kind
    ((or "int" "float" "decimal") 'sequ-el-results-number-face)
    ((or "date" "datetime") 'sequ-el-results-date-face)
    ("bool" 'sequ-el-results-bool-face)
    ("json" 'sequ-el-results-json-face)
    ("binary" 'sequ-el-results-binary-face)
    (_ 'sequ-el-results-string-face)))

(defun sequ-el-results--string-display-width (str)
  "Return display width of STR, using O(1) `length' for pure ASCII strings."
  (if (= (length str) (string-bytes str))
      (length str)
    (string-width str)))

(defun sequ-el-results--sanitize-cell-string (str)
  "Replace control linebreaks/tabs in STR so each row occupies one grid line."
  (if (or (string-search "\n" str)
          (string-search "\r" str)
          (string-search "\t" str))
      (let ((out (string-replace "\r\n" "↵" str)))
        (setq out (string-replace "\n" "↵" out))
        (setq out (string-replace "\r" "↵" out))
        (string-replace "\t" " " out))
    str))

(defun sequ-el-results--truncate-to-width (str max-width)
  "Truncate STR to fit within MAX-WIDTH display columns with an ellipsis."
  (if (<= max-width 1)
      "…"
    (let ((target (1- max-width)))
      (if (= (length str) (string-bytes str))
          (concat (substring str 0 target) "…")
        (concat (truncate-string-to-width str target nil nil nil) "…")))))

(defun sequ-el-results--format-cell-value (val)
  "Convert raw typed cell VAL to a single-line display string (nil -> \"NULL\")."
  (cond
   ((null val) "NULL")
   ((stringp val) (sequ-el-results--sanitize-cell-string val))
   ((numberp val) (number-to-string val))
   ((eq val t) "true")
   ((eq val :json-false) "false")
   (t (sequ-el-results--sanitize-cell-string (format "%s" val)))))

(defun sequ-el-results--current-slot ()
  "Return the currently displayed history slot plist, or nil."
  (when (and sequ-el--history-ring
             (> (ring-length sequ-el--history-ring) 0)
             (< sequ-el--history-index (ring-length sequ-el--history-ring)))
    (ring-ref sequ-el--history-ring sequ-el--history-index)))

;;; History Ring & Soft Byte-Budget Eviction

(defun sequ-el-results--retained-bytes (ring)
  "Return total retained payload bytes across non-evicted slots in RING."
  (let ((total 0)
        (len (ring-length ring)))
    (dotimes (i len)
      (let ((slot (ring-ref ring i)))
        (unless (plist-get slot :evicted)
          (setq total (+ total (or (plist-get slot :payload-bytes) 0))))))
    total))

(defun sequ-el-results--evict-slot (slot)
  "Evict row payload from history SLOT while keeping SQL and metadata."
  (plist-put slot :rows nil)
  (plist-put slot :truncated-cells nil)
  (plist-put slot :evicted t)
  slot)

(defun sequ-el-results--enforce-history-budget (ring &optional protect-index)
  "Evict oldest slots in RING when retained bytes exceed budget.
Respects `sequ-el-history-max-bytes'.  PROTECT-INDEX (default 0) is never
evicted so the actively viewed result stays intact."
  (let* ((keep-idx (or protect-index 0))
         (len (ring-length ring))
         (total (sequ-el-results--retained-bytes ring))
         (idx (1- len)))
    (while (and (> total sequ-el-history-max-bytes) (>= idx 0))
      (unless (= idx keep-idx)
        (let ((slot (ring-ref ring idx)))
          (unless (plist-get slot :evicted)
            (let ((slot-bytes (or (plist-get slot :payload-bytes) 0)))
              (sequ-el-results--evict-slot slot)
              (setq total (- total slot-bytes))))))
      (setq idx (1- idx)))
    total))

(defun sequ-el-results--make-slot (result meta)
  "Construct a history slot plist from JSON-RPC RESULT and META."
  (let* ((raw-cols (sequ-el-results--ensure-vector (plist-get result :columns)))
         (raw-rows (sequ-el-results--ensure-vector (plist-get result :rows)))
         (nrows (length raw-rows))
         (rows-vec (make-vector nrows nil)))
    (dotimes (i nrows)
      (aset rows-vec i (sequ-el-results--ensure-vector (aref raw-rows i))))
    (list :sql (plist-get meta :sql)
          :conn-id (plist-get meta :conn-id)
          :params (plist-get meta :params)
          :limit (or (plist-get meta :limit) 500)
          :max-cell-chars (or (plist-get meta :max-cell-chars) 4096)
          :columns raw-cols
          :rows rows-vec
          :truncated-cells (plist-get result :truncated_cells)
          :row-count (or (plist-get result :row_count) nrows)
          :has-more (eq (plist-get result :has_more) t)
          :exec-ms (or (plist-get result :exec_ms) 0)
          :fetch-ms (or (plist-get result :fetch_ms) 0)
          :payload-bytes (or (plist-get result :payload_bytes) 0)
          :warnings (plist-get result :warnings)
          :evicted nil
          :timestamp (float-time))))

;;; Header-Line & Status Banner

(defun sequ-el-results--escape-mode-line (str)
  "Escape `%' characters in STR for safe display in `header-line-format'."
  (if (string-search "%" str)
      (string-replace "%" "%%" str)
    str))

(defun sequ-el-results--format-duration (ms)
  "Format millisecond integer MS as seconds with two decimals (e.g. \"1.84s\")."
  (format "%.2fs" (/ (float (or ms 0)) 1000.0)))

(defun sequ-el-results--build-status-banner ()
  "Return the formatted status banner string for the current results slot."
  (let ((slot (sequ-el-results--current-slot)))
    (if (not slot)
        (or sequ-el-results--status-prefix "sequ-el: no results")
      (let* ((evicted (plist-get slot :evicted))
             (row-count (or (plist-get slot :row-count) 0))
             (visible-count (if sequ-el-results--visible-row-indices
                                (length sequ-el-results--visible-row-indices)
                              row-count))
             (has-more (plist-get slot :has-more))
             (rows-str (cond
                        (evicted
                         (format "%d%s rows [evicted]"
                                 row-count (if has-more "+" "")))
                        (has-more
                         (format "%d/%d+ rows" visible-count row-count))
                        ((/= visible-count row-count)
                         (format "%d/%d rows" visible-count row-count))
                        (t
                         (format "%d rows" row-count))))
             (exec-str (sequ-el-results--format-duration (plist-get slot :exec-ms)))
             (fetch-str (sequ-el-results--format-duration (plist-get slot :fetch-ms)))
             (hist-len (if sequ-el--history-ring (ring-length sequ-el--history-ring) 0))
             (hist-pos (if (> hist-len 0) (- hist-len sequ-el--history-index) 0))
             (badges (delq nil
                           (list
                            (when (> hist-len 0)
                              (format "[%d/%d]" hist-pos hist-len))
                            (when sequ-el--sort-state
                              "[sorted: preview]")
                            (when (and sequ-el--filter-term
                                       (not (string-empty-p sequ-el--filter-term)))
                              (format "[filter: %s]" sequ-el--filter-term)))))
             (core (format "%s | exec: %s | fetch: %s%s"
                           rows-str exec-str fetch-str
                           (if badges
                               (concat " " (mapconcat #'identity badges " "))
                             ""))))
        (if sequ-el-results--status-prefix
            (concat sequ-el-results--status-prefix " " core)
          core)))))

(defun sequ-el-results--build-column-header (columns col-widths)
  "Build the pre-rendered frozen column header string for COLUMNS and COL-WIDTHS."
  (let* ((ncols (length columns))
         (sep (propertize sequ-el-results-column-separator
                          'face 'sequ-el-results-separator-face))
         (sort-col (car-safe sequ-el--sort-state))
         (sort-dir (cdr-safe sequ-el--sort-state))
         (parts nil))
    (dotimes (c ncols)
      (when (> c 0)
        (push sep parts))
      (let* ((col (aref columns c))
             (raw-name (or (plist-get col :name) ""))
             (indicator (cond
                         ((and (eql sort-col c) (eq sort-dir 'asc)) " ▲")
                         ((and (eql sort-col c) (eq sort-dir 'desc)) " ▼")
                         (t "")))
             (label (concat raw-name indicator))
             (width (aref col-widths c))
             (lbl-width (sequ-el-results--string-display-width label))
             (fitted (if (> lbl-width width)
                         (sequ-el-results--truncate-to-width label width)
                       label))
             (fit-width (min lbl-width width))
             (pad (max 0 (- width fit-width)))
             (numeric (sequ-el-results--numeric-kind-p (plist-get col :kind)))
             (padded (if numeric
                         (concat (make-string pad ?\s) fitted)
                       (concat fitted (make-string pad ?\s)))))
        (push (propertize padded 'face 'sequ-el-results-header-face) parts)))
    (apply #'concat (nreverse parts))))

(defun sequ-el-results--slice-scrolled-header (header hscroll max-chars)
  "Return HEADER shifted left by HSCROLL columns and clipped to MAX-CHARS."
  (let ((len (length header)))
    (cond
     ((or (<= max-chars 0) (>= hscroll len)) "")
     (t (substring header hscroll (min len (+ hscroll max-chars)))))))

(defun sequ-el-results--header-line ()
  "Evaluate dynamic `header-line-format' with frozen headers and status banner."
  (let* ((banner (propertize (sequ-el-results--build-status-banner)
                             'face 'sequ-el-results-status-face))
         (header sequ-el-results--rendered-header))
    (sequ-el-results--escape-mode-line
     (if (string-empty-p header)
         banner
       (let* ((win-width (or (ignore-errors (window-body-width)) 120))
              (hscroll (or (ignore-errors (window-hscroll)) 0))
              (banner-w (sequ-el-results--string-display-width banner))
              (avail (- win-width banner-w 3)))
         (if (> avail 12)
             (let* ((visible-hdr (sequ-el-results--slice-scrolled-header
                                  header hscroll avail))
                    (hdr-w (sequ-el-results--string-display-width visible-hdr))
                    (gap (max 1 (- win-width hdr-w banner-w))))
               (concat visible-hdr (make-string gap ?\s) banner))
           (concat (sequ-el-results--slice-scrolled-header header hscroll win-width)
                   "  "
                   banner)))))))

;;; Single-Pass Grid Renderer

(defun sequ-el-results--render-evicted (slot)
  "Render an evicted history SLOT notice along with its preserved SQL and metadata."
  (let ((inhibit-read-only t))
    (setq sequ-el-results--col-widths nil
          sequ-el-results--visible-row-indices nil
          sequ-el-results--rendered-header "")
    (erase-buffer)
    (insert
     (concat
      (propertize "[Payload evicted — press g to re-run]\n\n"
                  'face 'sequ-el-results-evicted-face)
      (format "Connection: %s\n" (or (plist-get slot :conn-id) "unknown"))
      (format "Rows:       %d%s (%s bytes original payload)\n"
              (or (plist-get slot :row-count) 0)
              (if (plist-get slot :has-more) "+" "")
              (or (plist-get slot :payload-bytes) 0))
      (format "Timing:     exec %s | fetch %s\n\n"
              (sequ-el-results--format-duration (plist-get slot :exec-ms))
              (sequ-el-results--format-duration (plist-get slot :fetch-ms)))
      (propertize "SQL:\n" 'face 'sequ-el-results-header-face)
      (or (plist-get slot :sql) "")
      "\n"))
    (goto-char (point-min))))

(defun sequ-el-results--filter-indices (rows term)
  "Return list of row indices in ROWS matching case-insensitive substring TERM."
  (let ((needle (downcase term))
        (nrows (length rows))
        (matched nil))
    (dotimes (r nrows)
      (let* ((row (aref rows r))
             (ncols (length row))
             (c 0)
             (found nil))
        (while (and (< c ncols) (not found))
          (let ((cell-str (downcase (sequ-el-results--format-cell-value (aref row c)))))
            (when (string-search needle cell-str)
              (setq found t)))
          (setq c (1+ c)))
        (when found
          (push r matched))))
    (nreverse matched)))

(defun sequ-el-results--sort-indices (rows columns indices sort-state)
  "Sort row index list INDICES by SORT-STATE (COL-IDX . asc|desc).
Uses type-aware comparison for COLUMNS and always pushes NULL values last."
  (let* ((col-idx (car sort-state))
         (desc (eq (cdr sort-state) 'desc))
         (col (and (< col-idx (length columns)) (aref columns col-idx)))
         (kind (or (plist-get col :kind) "unknown"))
         (is-num (sequ-el-results--numeric-kind-p kind))
         (is-bool (equal kind "bool"))
         (non-null nil)
         (nans nil)
         (nulls nil))
    (dolist (r indices)
      (let* ((row (aref rows r))
             (val (and (< col-idx (length row)) (aref row col-idx))))
        (cond
         ((null val)
          (push r nulls))
         (is-num
          (cond
           ((numberp val)
            (push (cons val r) non-null))
           ((equal val "NaN")
            (push r nans))
           ((equal val "Infinity")
            (push (cons 1.0e+INF r) non-null))
           ((equal val "-Infinity")
            (push (cons -1.0e+INF r) non-null))
           ((stringp val)
            (push (cons (string-to-number val) r) non-null))
           (t
            (push r nans))))
         (is-bool
          (push (cons (if (eq val t) 1 0) r) non-null))
         (t
          (push (cons (if (stringp val)
                          val
                        (sequ-el-results--format-cell-value val))
                      r)
                non-null)))))
    ;; Preserve original relative order prior to stable sort
    (setq non-null (nreverse non-null)
          nans (nreverse nans)
          nulls (nreverse nulls))
    (setq non-null
          (cond
           ((or is-num is-bool)
            (if desc
                (sort non-null (lambda (a b) (> (car a) (car b))))
              (sort non-null (lambda (a b) (< (car a) (car b))))))
           (t
            (if desc
                (sort non-null (lambda (a b) (string< (car b) (car a))))
              (sort non-null (lambda (a b) (string< (car a) (car b))))))))
    (let* ((total (+ (length non-null) (length nans) (length nulls)))
           (out (make-vector total 0))
           (pos 0))
      (dolist (pair non-null)
        (aset out pos (cdr pair))
        (setq pos (1+ pos)))
      (dolist (r nans)
        (aset out pos r)
        (setq pos (1+ pos)))
      (dolist (r nulls)
        (aset out pos r)
        (setq pos (1+ pos)))
      out)))

(defun sequ-el-results--compute-visible-indices (rows &optional columns)
  "Return a vector of row indices into ROWS applying filter and sort state."
  (let* ((cols (or columns sequ-el--columns []))
         (has-filter (and sequ-el--filter-term
                          (not (string-empty-p sequ-el--filter-term))))
         (has-sort (and sequ-el--sort-state
                        (< (car sequ-el--sort-state) (length cols)))))
    (if (and (not has-filter) (not has-sort))
        (let* ((nrows (length rows))
               (indices (make-vector nrows 0)))
          (dotimes (i nrows)
            (aset indices i i))
          indices)
      (let ((idx-list (if has-filter
                          (sequ-el-results--filter-indices rows sequ-el--filter-term)
                        (let ((nrows (length rows))
                              (acc nil))
                          (dotimes (i nrows)
                            (push i acc))
                          (nreverse acc)))))
        (if has-sort
            (sequ-el-results--sort-indices rows cols idx-list sequ-el--sort-state)
          (vconcat idx-list))))))

(defun sequ-el-results--render-grid ()
  "Render the current results data model in a single `insert' pass."
  (let ((slot (sequ-el-results--current-slot)))
    (cond
     ((null slot)
      (let ((inhibit-read-only t))
        (setq sequ-el-results--col-widths nil
              sequ-el-results--visible-row-indices nil
              sequ-el-results--rendered-header "")
        (erase-buffer)))
     ((plist-get slot :evicted)
      (sequ-el-results--render-evicted slot))
     (t
      (let* ((columns (or sequ-el--columns []))
             (rows (or sequ-el--rows []))
             (ncols (length columns))
             (visible-indices (sequ-el-results--compute-visible-indices rows))
             (nrows (length visible-indices))
             (max-col-w sequ-el-results-max-col-width)
             (inhibit-read-only t))
        (setq sequ-el-results--visible-row-indices visible-indices)
        (if (= ncols 0)
            (progn
              (setq sequ-el-results--col-widths []
                    sequ-el-results--rendered-header "")
              (erase-buffer)
              (insert (propertize "(Query executed; no result columns returned)\n"
                                  'face 'sequ-el-results-status-face))
              (goto-char (point-min)))
          ;; Pass 1: format cells and measure column widths in flat vectors
          (let* ((col-widths (make-vector ncols 0))
                 (col-numeric (make-vector ncols nil))
                 (col-faces (make-vector ncols 'sequ-el-results-string-face))
                 (sort-col (car-safe sequ-el--sort-state))
                 (total-cells (* nrows ncols))
                 (disp-strs (make-vector total-cells nil))
                 (disp-widths (make-vector total-cells 0))
                 (disp-nulls (make-vector total-cells nil))
                 (global-max-w 0))
            (dotimes (c ncols)
              (let* ((col (aref columns c))
                     (name (or (plist-get col :name) ""))
                     (kind (or (plist-get col :kind) "unknown"))
                     (hdr-w (+ (sequ-el-results--string-display-width name)
                               (if (eql sort-col c) 2 0)))
                     (clamped-hdr-w (min hdr-w max-col-w)))
                (aset col-widths c clamped-hdr-w)
                (aset col-numeric c (sequ-el-results--numeric-kind-p kind))
                (aset col-faces c (sequ-el-results--face-for-kind kind))))
            (dotimes (r nrows)
              (let ((row (aref rows (aref visible-indices r)))
                    (row-len 0)
                    (base (* r ncols)))
                (setq row-len (length row))
                (dotimes (c ncols)
                  (let* ((idx (+ base c))
                         (val (and (< c row-len) (aref row c)))
                         (is-null (null val))
                         (str (cond
                               (is-null "NULL")
                               ((stringp val)
                                (if (or (string-search "\n" val)
                                        (string-search "\r" val)
                                        (string-search "\t" val))
                                    (sequ-el-results--sanitize-cell-string val)
                                  val))
                               ((numberp val) (number-to-string val))
                               ((eq val t) "true")
                               ((eq val :json-false) "false")
                               (t (sequ-el-results--sanitize-cell-string
                                   (format "%s" val)))))
                         (w (cond
                             (is-null 4)
                             ((= (length str) (string-bytes str)) (length str))
                             (t (string-width str)))))
                    (when (> w max-col-w)
                      (setq str (sequ-el-results--truncate-to-width str max-col-w)
                            w max-col-w))
                    (when (> w (aref col-widths c))
                      (aset col-widths c w))
                    (aset disp-strs idx str)
                    (aset disp-widths idx w)
                    (aset disp-nulls idx is-null)))))
            (dotimes (c ncols)
              (let ((w (aref col-widths c)))
                (when (> w global-max-w)
                  (setq global-max-w w))))

            ;; Pre-build padding lookup table and plain separator
            (let* ((pad-table (make-vector (1+ global-max-w) ""))
                   (sep sequ-el-results-column-separator)
                   (sep-len (length sep))
                   (row-lines (make-vector nrows ""))
                   (cell-lens (make-vector total-cells 0)))
              (dotimes (i (1+ global-max-w))
                (aset pad-table i (make-string i ?\s)))

              ;; Pass 2: assemble plain unpropertized rows (zero per-cell concat)
              (let ((parts (make-list (1- (* 3 ncols)) nil)))
                (dotimes (r nrows)
                  (let ((base (* r ncols))
                        (tail parts))
                    (dotimes (c ncols)
                      (when (> c 0)
                        (setcar tail sep)
                        (setq tail (cdr tail)))
                      (let* ((idx (+ base c))
                             (str (aref disp-strs idx))
                             (w (aref disp-widths idx))
                             (is-null (aref disp-nulls idx))
                             (pad-len (- (aref col-widths c) w))
                             (pad-str (aref pad-table pad-len)))
                        (aset cell-lens idx (+ (length str) pad-len))
                        (if (and (aref col-numeric c) (not is-null))
                            (progn
                              (setcar tail pad-str)
                              (setq tail (cdr tail))
                              (setcar tail str)
                              (setq tail (cdr tail)))
                          (setcar tail str)
                          (setq tail (cdr tail))
                          (setcar tail pad-str)
                          (setq tail (cdr tail)))))
                    (aset row-lines r (apply #'concat parts)))))

              (setq sequ-el-results--col-widths col-widths
                    sequ-el-results--rendered-header
                    (sequ-el-results--build-column-header columns col-widths))
              ;; Single insert pass, then paint cell properties in-place
              (erase-buffer)
              (if (= nrows 0)
                  (insert (propertize "(0 rows)\n" 'face 'sequ-el-results-status-face))
                (insert (mapconcat #'identity row-lines "\n") "\n")
                (put-text-property (point-min) (point-max)
                                   'face 'sequ-el-results-separator-face)
                (let ((pos (point-min)))
                  (dotimes (r nrows)
                    (let ((orig-r (aref visible-indices r))
                          (base (* r ncols)))
                      (dotimes (c ncols)
                        (when (> c 0)
                          (setq pos (+ pos sep-len)))
                        (let* ((idx (+ base c))
                               (end (+ pos (aref cell-lens idx)))
                               (face (if (aref disp-nulls idx)
                                         'sequ-el-results-null-face
                                       (aref col-faces c))))
                          (set-text-properties
                           pos end
                           (list 'face face 'sequ-el-cell (cons orig-r c)))
                          (setq pos end)))
                      (setq pos (1+ pos))))))
              (goto-char (point-min)))))))))
  (force-mode-line-update))

;;; Cell Accessors

(defun sequ-el-results-cell-at-point (&optional pos)
  "Return (ROW-IDX . COL-IDX) for the cell at POS (default `point'), or nil.
Falls back to adjacent cells on the same line if POS sits on a separator."
  (let ((p (or pos (point))))
    (or (get-text-property p 'sequ-el-cell)
        (and (> p (line-beginning-position))
             (get-text-property (1- p) 'sequ-el-cell))
        (save-excursion
          (goto-char p)
          (let ((eol (line-end-position))
                (found nil))
            (while (and (< (point) eol) (not found))
              (setq found (get-text-property (point) 'sequ-el-cell))
              (unless found (forward-char 1)))
            found)))))

(defun sequ-el-results-cell-truncated-p (row-idx col-idx)
  "Return non-nil if (ROW-IDX, COL-IDX) was wire-truncated by the backend."
  (when-let* ((slot (sequ-el-results--current-slot))
              (truncs (plist-get slot :truncated-cells)))
    (let ((len (length truncs))
          (i 0)
          (found nil))
      (while (and (< i len) (not found))
        (let ((pair (if (vectorp truncs) (aref truncs i) (nth i truncs))))
          (when (and pair
                     (eql (if (vectorp pair) (aref pair 0) (car pair)) row-idx)
                     (eql (if (vectorp pair) (aref pair 1) (cadr pair)) col-idx))
            (setq found t)))
        (setq i (1+ i)))
      found)))

(defun sequ-el-results--goto-column (col-idx)
  "Move point to the first row at column COL-IDX when visible."
  (goto-char (point-min))
  (let ((eol (line-end-position)))
    (while (and (< (point) eol)
                (not (eql (cdr-safe (get-text-property (point) 'sequ-el-cell))
                          col-idx)))
      (let ((next (next-single-property-change (point) 'sequ-el-cell nil eol)))
        (goto-char (or next eol))))))

;;; Sorting, Filtering & Yank Helpers

(defun sequ-el-results-cycle-sort ()
  "Cycle sort on the column at point: ASC -> DESC -> original (`s')."
  (interactive)
  (let ((cell (sequ-el-results-cell-at-point)))
    (unless cell
      (user-error "No cell at point to sort"))
    (let* ((col-idx (cdr cell))
           (cur sequ-el--sort-state)
           (next-state (cond
                        ((and cur (eql (car cur) col-idx) (eq (cdr cur) 'asc))
                         (cons col-idx 'desc))
                        ((and cur (eql (car cur) col-idx) (eq (cdr cur) 'desc))
                         nil)
                        (t
                         (cons col-idx 'asc)))))
      (setq sequ-el--sort-state next-state)
      (sequ-el-results--render-grid)
      (sequ-el-results--goto-column col-idx))))

(defun sequ-el-results-filter (&optional term)
  "Filter visible preview rows by case-insensitive substring TERM (`f')."
  (interactive)
  (let ((input (if (called-interactively-p 'any)
                   (read-string "Filter preview rows: " (or sequ-el--filter-term ""))
                 (or term ""))))
    (setq sequ-el--filter-term (if (string-empty-p input) nil input))
    (sequ-el-results--render-grid)))

(defun sequ-el-results-clear-filter ()
  "Clear active preview filter (`F')."
  (interactive)
  (setq sequ-el--filter-term nil)
  (sequ-el-results--render-grid))

(defun sequ-el-results--format-raw-cell (val)
  "Format raw typed cell VAL for clipboard yank."
  (cond
   ((null val) "NULL")
   ((stringp val) val)
   ((numberp val) (number-to-string val))
   ((eq val t) "true")
   ((eq val :json-false) "false")
   (t (format "%s" val))))

(defun sequ-el-results-yank-cell ()
  "Yank raw cell value at point (untruncated by grid column width) (`y')."
  (interactive)
  (let ((cell (sequ-el-results-cell-at-point)))
    (unless cell
      (user-error "No cell at point"))
    (let* ((val (sequ-el-results-value-at-point))
           (text (sequ-el-results--format-raw-cell val))
           (trunc (sequ-el-results-cell-truncated-p (car cell) (cdr cell))))
      (kill-new text)
      (message "Yanked cell (%d chars)%s"
               (length text)
               (if trunc " [wire-truncated]" ""))
      text)))

(defun sequ-el-results--format-csv-field (val)
  "Format raw typed cell VAL as an RFC 4180 CSV field."
  (cond
   ((null val) "")
   ((eq val t) "true")
   ((eq val :json-false) "false")
   ((numberp val) (number-to-string val))
   (t
    (let ((s (if (stringp val) val (format "%s" val))))
      (if (or (string-search "," s)
              (string-search "\"" s)
              (string-search "\n" s)
              (string-search "\r" s))
          (concat "\"" (string-replace "\"" "\"\"" s) "\"")
        s)))))

(defun sequ-el-results--format-row-csv (row)
  "Format raw row vector ROW as a single RFC 4180 CSV line."
  (let* ((n (length row))
         (fields (make-list n nil))
         (tail fields))
    (dotimes (i n)
      (setcar tail (sequ-el-results--format-csv-field (aref row i)))
      (setq tail (cdr tail)))
    (mapconcat #'identity fields ",")))

(defun sequ-el-results-yank-row-csv ()
  "Yank the current row as an RFC 4180 CSV line (`Y')."
  (interactive)
  (let ((row (sequ-el-results-row-at-point)))
    (unless row
      (user-error "No row at point"))
    (let ((csv (sequ-el-results--format-row-csv row)))
      (kill-new csv)
      (message "Yanked row as CSV (%d columns)" (length row))
      csv)))

(defun sequ-el-results--format-sql-literal (val kind)
  "Format non-NULL raw value VAL of column KIND as a SQL literal."
  (cond
   ((and (sequ-el-results--numeric-kind-p kind) (numberp val))
    (number-to-string val))
   ((and (sequ-el-results--numeric-kind-p kind)
         (stringp val)
         (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" val))
    val)
   ((eq val t) "TRUE")
   ((eq val :json-false) "FALSE")
   (t
    (let ((s (if (stringp val) val (format "%s" val))))
      (concat "'" (string-replace "'" "''" s) "'")))))

(defun sequ-el-results--format-column-sql-in (values kind)
  "Format list of VALUES of column KIND as SQL `IN (...)', skipping NULLs."
  (let ((seen (make-hash-table :test #'equal))
        (items nil))
    (dolist (val values)
      (unless (null val)
        (let ((lit (sequ-el-results--format-sql-literal val kind)))
          (unless (gethash lit seen)
            (puthash lit t seen)
            (push lit items)))))
    (unless items
      (user-error "No non-NULL values in column"))
    (format "IN (%s)" (mapconcat #'identity (nreverse items) ", "))))

(defun sequ-el-results--visible-column-values (col-idx)
  "Return list of raw values in column COL-IDX across visible rows."
  (let* ((rows (or sequ-el--rows []))
         (indices (or sequ-el-results--visible-row-indices []))
         (n (length indices))
         (vals nil))
    (dotimes (i n)
      (let ((row (aref rows (aref indices i))))
        (push (and (< col-idx (length row)) (aref row col-idx)) vals)))
    (nreverse vals)))

(defun sequ-el-results-yank-column-sql-in ()
  "Yank visible non-NULL values of column at point as SQL `IN (...)' (`I')."
  (interactive)
  (let ((cell (sequ-el-results-cell-at-point))
        (col (sequ-el-results-column-at-point)))
    (unless (and cell col)
      (user-error "No column at point"))
    (let* ((vals (sequ-el-results--visible-column-values (cdr cell)))
           (formatted (sequ-el-results--format-column-sql-in
                       vals (or (plist-get col :kind) "unknown"))))
      (kill-new formatted)
      (message "Yanked column `%s' as SQL IN (...)" (plist-get col :name))
      formatted)))

(defun sequ-el-results--format-python-literal (val)
  "Format raw typed value VAL as a Python literal."
  (cond
   ((null val) "None")
   ((eq val t) "True")
   ((eq val :json-false) "False")
   ((numberp val) (number-to-string val))
   (t
    (let ((s (if (stringp val) val (format "%s" val))))
      (setq s (string-replace "\\" "\\\\" s))
      (setq s (string-replace "'" "\\'" s))
      (setq s (string-replace "\n" "\\n" s))
      (setq s (string-replace "\r" "\\r" s))
      (setq s (string-replace "\t" "\\t" s))
      (concat "'" s "'")))))

(defun sequ-el-results--format-column-python-list (values)
  "Format list of raw VALUES as a Python list literal `[...]'."
  (format "[%s]" (mapconcat #'sequ-el-results--format-python-literal values ", ")))

(defun sequ-el-results-yank-column-python-list ()
  "Yank visible values of column at point as a Python list (`P')."
  (interactive)
  (let ((cell (sequ-el-results-cell-at-point))
        (col (sequ-el-results-column-at-point)))
    (unless (and cell col)
      (user-error "No column at point"))
    (let* ((vals (sequ-el-results--visible-column-values (cdr cell)))
           (formatted (sequ-el-results--format-column-python-list vals)))
      (kill-new formatted)
      (message "Yanked column `%s' as Python list (%d items)"
               (plist-get col :name) (length vals))
      formatted)))

(defun sequ-el-results-value-at-point (&optional pos)
  "Return the raw typed cell value from `sequ-el--rows' at POS, or nil."
  (when-let* ((cell (sequ-el-results-cell-at-point pos))
              (row-idx (car cell))
              (col-idx (cdr cell))
              (rows sequ-el--rows))
    (when (and (< row-idx (length rows))
               (< col-idx (length (aref rows row-idx))))
      (aref (aref rows row-idx) col-idx))))

(defun sequ-el-results-row-at-point (&optional pos)
  "Return the raw typed row vector from `sequ-el--rows' at POS, or nil."
  (when-let* ((cell (sequ-el-results-cell-at-point pos))
              (row-idx (car cell))
              (rows sequ-el--rows))
    (when (< row-idx (length rows))
      (aref rows row-idx))))

(defun sequ-el-results-column-at-point (&optional pos)
  "Return the column metadata plist from `sequ-el--columns' at POS, or nil."
  (when-let* ((cell (sequ-el-results-cell-at-point pos))
              (col-idx (cdr cell))
              (cols sequ-el--columns))
    (when (< col-idx (length cols))
      (aref cols col-idx))))

;;; Slot Activation & Buffer Management

(defun sequ-el-results--load-slot (index)
  "Activate history slot at INDEX and re-render the grid."
  (when (and sequ-el--history-ring (> (ring-length sequ-el--history-ring) 0))
    (let* ((clamped (max 0 (min index (1- (ring-length sequ-el--history-ring)))))
           (slot (ring-ref sequ-el--history-ring clamped)))
      (setq sequ-el--history-index clamped
            sequ-el--columns (plist-get slot :columns)
            sequ-el--rows (plist-get slot :rows)
            sequ-el--sort-state nil
            sequ-el--filter-term nil)
      (sequ-el-results--render-grid))))

(defun sequ-el-results-get-buffer (source-buffer)
  "Return (creating if needed) the dedicated results buffer for SOURCE-BUFFER."
  (let* ((src (if (buffer-live-p source-buffer) source-buffer (current-buffer)))
         (existing (with-current-buffer src sequ-el--results-buffer)))
    (if (buffer-live-p existing)
        existing
      (let* ((buf-name (format "*sequ-el: %s*" (buffer-name src)))
             (res-buf (get-buffer-create buf-name)))
        (with-current-buffer res-buf
          (unless (derived-mode-p 'sequ-el-results-mode)
            (sequ-el-results-mode))
          (setq sequ-el-results--source-buffer src)
          (unless sequ-el--history-ring
            (setq sequ-el--history-ring (make-ring sequ-el-history-size))))
        (with-current-buffer src
          (setq sequ-el--results-buffer res-buf))
        res-buf))))

(defun sequ-el-results-display (result meta &optional no-pop)
  "Store RESULT with META in the SQL buffer's history ring and render it.
When NO-POP is non-nil, update the buffer without calling `display-buffer'."
  (let* ((src-buf (or (plist-get meta :source-buffer) (current-buffer)))
         (res-buf (sequ-el-results-get-buffer src-buf))
         (slot (sequ-el-results--make-slot result meta)))
    (with-current-buffer res-buf
      (unless sequ-el--history-ring
        (setq sequ-el--history-ring (make-ring sequ-el-history-size)))
      (ring-insert sequ-el--history-ring slot)
      (sequ-el-results--enforce-history-budget sequ-el--history-ring 0)
      (sequ-el-results--load-slot 0))
    (unless no-pop
      (display-buffer res-buf sequ-el-results-display-buffer-action))
    res-buf))

;;; History Navigation & Re-Run Commands

(defun sequ-el-results-history-prev ()
  "Step backward to an older query in the 5-slot history ring (`[')."
  (interactive)
  (let ((len (if sequ-el--history-ring (ring-length sequ-el--history-ring) 0)))
    (if (>= (1+ sequ-el--history-index) len)
        (message "sequ-el: already at oldest query in history")
      (sequ-el-results--load-slot (1+ sequ-el--history-index)))))

(defun sequ-el-results-history-next ()
  "Step forward to a newer query in the 5-slot history ring (`]')."
  (interactive)
  (if (<= sequ-el--history-index 0)
      (message "sequ-el: already at newest query in history")
    (sequ-el-results--load-slot (1- sequ-el--history-index))))

(defun sequ-el-results-rerun ()
  "Re-run the SQL query stored in the current history slot (`g')."
  (interactive)
  (let ((slot (sequ-el-results--current-slot)))
    (unless slot
      (user-error "No query in history to re-run"))
    (let ((sql (plist-get slot :sql))
          (conn-id (plist-get slot :conn-id))
          (bind-params (plist-get slot :params))
          (limit (or (plist-get slot :limit) 500))
          (max-cell-chars (or (plist-get slot :max-cell-chars) 4096))
          (res-buf (current-buffer))
          (target-slot slot))
      (unless (and sql conn-id)
        (user-error "Current history slot is missing SQL or connection metadata"))
      (sequ-el-rpc-execute
       conn-id sql
       :limit limit
       :max-cell-chars max-cell-chars
       :params bind-params
       :buffer sequ-el-results--source-buffer
       :success-fn
       (lambda (result)
         (when (buffer-live-p res-buf)
           (with-current-buffer res-buf
             (let ((fresh (sequ-el-results--make-slot
                           result (list :sql sql :conn-id conn-id)))
                   (slot-idx nil)
                   (len (ring-length sequ-el--history-ring)))
               (dotimes (i len)
                 (when (eq (ring-ref sequ-el--history-ring i) target-slot)
                   (setq slot-idx i)))
               (if slot-idx
                   (progn
                     ;; Re-hydrate the existing slot in-place
                     (dolist (k '(:columns :rows :truncated-cells :row-count
                                  :has-more :exec-ms :fetch-ms :payload-bytes
                                  :warnings :evicted :timestamp))
                       (plist-put target-slot k (plist-get fresh k)))
                     (sequ-el-results--enforce-history-budget
                      sequ-el--history-ring slot-idx)
                     (sequ-el-results--load-slot slot-idx))
                 ;; Slot was rotated out while query ran; push as newest
                 (ring-insert sequ-el--history-ring fresh)
                 (sequ-el-results--enforce-history-budget sequ-el--history-ring 0)
                 (sequ-el-results--load-slot 0))))))
       :error-fn
       (lambda (err)
         (message "sequ-el [%s] re-run error: %s"
                  conn-id (or (plist-get err :message) err)))))))

;;; Major Mode & Keymaps

(defvar sequ-el-results-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "s") #'sequ-el-results-cycle-sort)
    (define-key map (kbd "f") #'sequ-el-results-filter)
    (define-key map (kbd "F") #'sequ-el-results-clear-filter)
    (define-key map (kbd "y") #'sequ-el-results-yank-cell)
    (define-key map (kbd "Y") #'sequ-el-results-yank-row-csv)
    (define-key map (kbd "I") #'sequ-el-results-yank-column-sql-in)
    (define-key map (kbd "P") #'sequ-el-results-yank-column-python-list)
    (define-key map (kbd "v") #'sequ-el-record-view-row)
    (define-key map (kbd "RET") #'sequ-el-record-view-cell)
    (define-key map (kbd "p") #'sequ-el-record-profile-column)
    (define-key map (kbd "[") #'sequ-el-results-history-prev)
    (define-key map (kbd "]") #'sequ-el-results-history-next)
    (define-key map (kbd "g") #'sequ-el-results-rerun)
    (define-key map (kbd "x") #'sequ-el-export)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-results-mode'.")

(define-derived-mode sequ-el-results-mode special-mode "sequ-el-results"
  "Read-only major mode for displaying tabular SQL results in `sequ-el'."
  :group 'sequ-el-results
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (buffer-disable-undo)
  (setq-local header-line-format '((:eval (sequ-el-results--header-line))))
  (unless sequ-el--history-ring
    (setq-local sequ-el--history-ring (make-ring sequ-el-history-size))))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'sequ-el-results-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal sequ-el-results-mode-map
      (kbd "s") #'sequ-el-results-cycle-sort
      (kbd "f") #'sequ-el-results-filter
      (kbd "F") #'sequ-el-results-clear-filter
      (kbd "y") #'sequ-el-results-yank-cell
      (kbd "Y") #'sequ-el-results-yank-row-csv
      (kbd "I") #'sequ-el-results-yank-column-sql-in
      (kbd "P") #'sequ-el-results-yank-column-python-list
      (kbd "v") #'sequ-el-record-view-row
      (kbd "RET") #'sequ-el-record-view-cell
      (kbd "p") #'sequ-el-record-profile-column
      (kbd "[") #'sequ-el-results-history-prev
      (kbd "]") #'sequ-el-results-history-next
      (kbd "g") #'sequ-el-results-rerun
      (kbd "x") #'sequ-el-export
      (kbd "q") #'quit-window)))

(provide 'sequ-el-results)
;;; sequ-el-results.el ends here
