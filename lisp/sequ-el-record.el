;;; sequ-el-record.el --- Vertical record viewer & full cell inspector -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Provides vertical record inspection (`v' -> Column | Type | Value table)
;; and full cell inspection (`RET') popups for `sequ-el-results-mode'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'sequ-el-rpc)
(require 'sequ-el-results)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

(defgroup sequ-el-record nil
  "Record viewer and cell inspector settings for sequ-el."
  :group 'sequ-el
  :prefix "sequ-el-record-")

(defcustom sequ-el-record-buffer-name "*sequ-el record*"
  "Buffer name for vertical record inspection (`v')."
  :type 'string
  :group 'sequ-el-record)

(defcustom sequ-el-cell-buffer-name "*sequ-el cell*"
  "Buffer name for full cell inspection (`RET')."
  :type 'string
  :group 'sequ-el-record)

(defcustom sequ-el-profile-buffer-name "*sequ-el profile*"
  "Buffer name for one-key column profiling (`p' / `C-u p')."
  :type 'string
  :group 'sequ-el-record)

(defcustom sequ-el-explain-buffer-name "*sequ-el explain*"
  "Buffer name for formatted query execution plans (`SPC m E')."
  :type 'string
  :group 'sequ-el-record)

(defcustom sequ-el-record-display-action
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . right)
    (window-width . 0.4))
  "Display action alist for record and cell inspection popups."
  :type 'sexp
  :group 'sequ-el-record)

(defvar-local sequ-el-record--raw-cell-text nil
  "Raw cell text stored in `*sequ-el cell*' for one-key yanking.")

;;; Modes & Keymaps

(defun sequ-el-record-yank-value ()
  "Yank the raw field value at point in `*sequ-el record*' (`y')."
  (interactive)
  (let ((val (get-text-property (point) 'sequ-el-record-value)))
    (unless val
      (user-error "No field value on current line"))
    (kill-new val)
    (message "Yanked record field (%d chars)" (length val))
    val))

(defun sequ-el-cell-view-yank ()
  "Yank the full raw cell text from `*sequ-el cell*' (`y')."
  (interactive)
  (let ((text (or sequ-el-record--raw-cell-text "")))
    (kill-new text)
    (message "Yanked full cell (%d chars)" (length text))
    text))

(defvar sequ-el-record-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "y") #'sequ-el-record-yank-value)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-record-mode'.")

(define-derived-mode sequ-el-record-mode special-mode "sequ-el-record"
  "Read-only major mode for vertical `Column | Type | Value' record inspection."
  :group 'sequ-el-record
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (buffer-disable-undo))

(defvar sequ-el-cell-view-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "y") #'sequ-el-cell-view-yank)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-cell-view-mode'.")

(define-derived-mode sequ-el-cell-view-mode special-mode "sequ-el-cell"
  "Read-only major mode for inspecting the full text of a single SQL cell."
  :group 'sequ-el-record
  (setq-local truncate-lines nil)
  (setq-local word-wrap t)
  (setq-local buffer-read-only t)
  (buffer-disable-undo))

(defvar sequ-el-profile-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "y") #'sequ-el-profile-yank)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-profile-mode'.")

(defun sequ-el-profile-yank ()
  "Copy the entire column profile report from `*sequ-el profile*' (`y')."
  (interactive)
  (let ((text (buffer-substring-no-properties (point-min) (point-max))))
    (kill-new text)
    (message "Yanked column profile (%d chars)" (length text))
    text))

(define-derived-mode sequ-el-profile-mode special-mode "sequ-el-profile"
  "Read-only major mode for displaying column profiling statistics."
  :group 'sequ-el-record
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (buffer-disable-undo))

(defvar sequ-el-explain-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "y") #'sequ-el-profile-yank)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-explain-mode'.")

(defconst sequ-el-explain--font-lock-keywords
  '(("\\b\\(Seq Scan\\|TABLE ACCESS FULL\\|SCAN\\|Table Scan\\)\\b" . font-lock-warning-face)
    ("\\b\\(Index Only Scan\\|Index Scan\\|INDEX RANGE SCAN\\|SEARCH\\|Index Seek\\)\\b"
     . font-lock-type-face)
    ("\\b\\(Hash Join\\|Merge Join\\|Nested Loop\\|Sort\\|Aggregate\\|Limit\\|Gather\\)\\b"
     . font-lock-keyword-face)
    ("\\b\\(cost=[0-9.]+\\.\\.[0-9.]+\\|actual time=[0-9.]+\\.\\.[0-9.]+\\|rows=[0-9]+\\)"
     . font-lock-constant-face))
  "Font-lock rules highlighting key operators in execution plans.")

(define-derived-mode sequ-el-explain-mode special-mode "sequ-el-explain"
  "Read-only major mode for inspecting dialect-aware SQL EXPLAIN plans."
  :group 'sequ-el-record
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (setq-local font-lock-defaults '(sequ-el-explain--font-lock-keywords t))
  (buffer-disable-undo))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'sequ-el-record-mode 'normal)
    (evil-set-initial-state 'sequ-el-cell-view-mode 'normal)
    (evil-set-initial-state 'sequ-el-profile-mode 'normal)
    (evil-set-initial-state 'sequ-el-explain-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal sequ-el-record-mode-map
      (kbd "y") #'sequ-el-record-yank-value
      (kbd "q") #'quit-window)
    (evil-define-key* 'normal sequ-el-cell-view-mode-map
      (kbd "y") #'sequ-el-cell-view-yank
      (kbd "q") #'quit-window)
    (evil-define-key* 'normal sequ-el-profile-mode-map
      (kbd "y") #'sequ-el-profile-yank
      (kbd "q") #'quit-window)
    (evil-define-key* 'normal sequ-el-explain-mode-map
      (kbd "y") #'sequ-el-profile-yank
      (kbd "q") #'quit-window)))

;;; Formatting Helpers

(defun sequ-el-record--pretty-json (str)
  "Return pretty-printed JSON if STR parses cleanly as JSON, else STR."
  (condition-case nil
      (with-temp-buffer
        (insert str)
        (json-pretty-print-buffer)
        (buffer-string))
    (error str)))

;;; Interactive Viewers

;;;###autoload
(defun sequ-el-record-view-row (&optional no-pop)
  "Open vertical `Column | Type | Value' view for the row at point (`v').
When NO-POP is non-nil, populate the buffer without calling `display-buffer'."
  (interactive)
  (let ((cell (sequ-el-results-cell-at-point))
        (row (sequ-el-results-row-at-point))
        (cols sequ-el--columns))
    (unless (and cell row cols)
      (user-error "No row at point to inspect"))
    (let* ((row-idx (car cell))
           (ncols (length cols))
           (name-w (length "Column"))
           (type-w (length "Type"))
           (buf (get-buffer-create sequ-el-record-buffer-name))
           (sep (propertize " | " 'face 'sequ-el-results-separator-face)))
      (dotimes (c ncols)
        (let* ((col (aref cols c))
               (name (or (plist-get col :name) ""))
               (rtype (or (plist-get col :raw_type) (plist-get col :kind) "")))
          (setq name-w (max name-w (string-width name))
                type-w (max type-w (string-width rtype)))))
      (with-current-buffer buf
        (unless (derived-mode-p 'sequ-el-record-mode)
          (sequ-el-record-mode))
        (let ((inhibit-read-only t)
              (indent (make-string (+ name-w type-w 6) ?\s)))
          (erase-buffer)
          (setq-local header-line-format
                      (propertize
                       (format " Row %d (%d columns)  [y: yank value | q: close]"
                               (1+ row-idx) ncols)
                       'face 'sequ-el-results-status-face))
          (insert
           (propertize (format (format "%%-%ds" name-w) "Column")
                       'face 'sequ-el-results-header-face)
           sep
           (propertize (format (format "%%-%ds" type-w) "Type")
                       'face 'sequ-el-results-header-face)
           sep
           (propertize "Value" 'face 'sequ-el-results-header-face)
           "\n"
           (propertize (concat (make-string name-w ?-) "-+-"
                               (make-string type-w ?-) "-+-"
                               (make-string 24 ?-))
                       'face 'sequ-el-results-separator-face)
           "\n")
          (dotimes (c ncols)
            (let* ((col (aref cols c))
                   (name (or (plist-get col :name) ""))
                   (rtype (or (plist-get col :raw_type) (plist-get col :kind) ""))
                   (kind (or (plist-get col :kind) "unknown"))
                   (val (and (< c (length row)) (aref row c)))
                   (is-null (null val))
                   (raw-str (sequ-el-results--format-raw-cell val))
                   (lines (split-string raw-str "\n"))
                   (val-face (if is-null
                                 'sequ-el-results-null-face
                               (sequ-el-results--face-for-kind kind)))
                   (line-start (point)))
              (insert
               (propertize (concat name (make-string (max 0 (- name-w (string-width name))) ?\s))
                           'face 'sequ-el-results-header-face)
               sep
               (propertize (concat rtype (make-string (max 0 (- type-w (string-width rtype))) ?\s))
                           'face 'font-lock-type-face)
               sep
               (propertize (car lines) 'face val-face)
               "\n")
              (dolist (cont (cdr lines))
                (insert indent (propertize cont 'face val-face) "\n"))
              (put-text-property line-start (point) 'sequ-el-record-value raw-str)))
          (goto-char (point-min))))
      (unless no-pop
        (display-buffer buf sequ-el-record-display-action))
      buf)))

;;;###autoload
(defun sequ-el-record-view-cell (&optional no-pop)
  "Open full cell viewer for the cell at point (`RET').
When NO-POP is non-nil, populate the buffer without calling `display-buffer'."
  (interactive)
  (let ((cell (sequ-el-results-cell-at-point))
        (col (sequ-el-results-column-at-point)))
    (unless (and cell col)
      (user-error "No cell at point to inspect"))
    (let* ((row-idx (car cell))
           (col-idx (cdr cell))
           (val (sequ-el-results-value-at-point))
           (is-null (null val))
           (name (or (plist-get col :name) ""))
           (rtype (or (plist-get col :raw_type) (plist-get col :kind) ""))
           (kind (or (plist-get col :kind) "unknown"))
           (trunc (sequ-el-results-cell-truncated-p row-idx col-idx))
           (raw-str (sequ-el-results--format-raw-cell val))
           (display-str (if (and (equal kind "json") (not is-null))
                            (sequ-el-record--pretty-json raw-str)
                          raw-str))
           (buf (get-buffer-create sequ-el-cell-buffer-name)))
      (with-current-buffer buf
        (unless (derived-mode-p 'sequ-el-cell-view-mode)
          (sequ-el-cell-view-mode))
        (let ((inhibit-read-only t))
          (erase-buffer)
          (setq sequ-el-record--raw-cell-text raw-str)
          (setq-local header-line-format
                      (propertize
                       (format " %s (%s) | Row %d%s  [y: yank | q: close]"
                               (sequ-el-results--escape-mode-line name)
                               (sequ-el-results--escape-mode-line rtype)
                               (1+ row-idx)
                               (if trunc " [wire-truncated]" ""))
                       'face 'sequ-el-results-status-face))
          (insert (propertize display-str
                              'face (if is-null
                                        'sequ-el-results-null-face
                                      (sequ-el-results--face-for-kind kind)))
                  "\n")
          (goto-char (point-min))))
      (unless no-pop
        (display-buffer buf sequ-el-record-display-action))
      buf)))

;;; One-Key Column Profiler (`p' client-side, `C-u p' server-side)

(defun sequ-el-record--parse-finite-number (val)
  "Convert VAL to a finite number when possible, else return nil."
  (cond
   ((integerp val) val)
   ((floatp val)
    (unless (or (isnan val) (= val 1.0e+INF) (= val -1.0e+INF))
      val))
   ((and (stringp val)
         (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[eE][+-]?[0-9]+\\)?\\'" val))
    (let ((n (string-to-number val)))
      (cond
       ((integerp n) n)
       ((and (floatp n) (not (or (isnan n) (= n 1.0e+INF) (= n -1.0e+INF)))) n)
       (t nil))))
   (t nil)))

(defun sequ-el-record--compute-profile (values kind)
  "Compute summary profile statistics plist over VALUES of column KIND."
  (let* ((row-count (length values))
         (null-count 0)
         (freq (make-hash-table :test #'equal))
         (is-num (sequ-el-results--numeric-kind-p kind))
         (is-str (equal kind "string"))
         (nums nil)
         (str-min nil)
         (str-max nil)
         (min-len nil)
         (max-len nil))
    (dolist (val values)
      (if (null val)
          (setq null-count (1+ null-count))
        (let ((disp (sequ-el-results--format-cell-value val)))
          (puthash disp (1+ (or (gethash disp freq) 0)) freq)
          (if is-num
              (when-let* ((n (sequ-el-record--parse-finite-number val)))
                (push n nums))
            (when (or (null str-min) (string< disp str-min))
              (setq str-min disp))
            (when (or (null str-max) (string< str-max disp))
              (setq str-max disp))
            (when is-str
              (let ((len (length (if (stringp val) val disp))))
                (when (or (null min-len) (< len min-len))
                  (setq min-len len))
                (when (or (null max-len) (> len max-len))
                  (setq max-len len))))))))
    (let* ((non-null (- row-count null-count))
           (null-pct (if (> row-count 0)
                         (* 100.0 (/ (float null-count) row-count))
                       0.0))
           (distinct-count (hash-table-count freq))
           (num-min nil)
           (num-max nil)
           (num-mean nil)
           (num-median nil)
           (freq-pairs nil))
      (when (and is-num nums)
        (let* ((sorted (vconcat (sort nums #'<)))
               (n (length sorted))
               (sum 0.0))
          (dotimes (i n)
            (setq sum (+ sum (aref sorted i))))
          (setq num-min (aref sorted 0)
                num-max (aref sorted (1- n))
                num-mean (/ sum (float n))
                num-median (if (cl-oddp n)
                               (float (aref sorted (/ n 2)))
                             (/ (+ (float (aref sorted (1- (/ n 2))))
                                   (float (aref sorted (/ n 2))))
                                2.0)))))
      (maphash (lambda (k cnt) (push (cons k cnt) freq-pairs)) freq)
      (setq freq-pairs
            (sort freq-pairs
                  (lambda (a b)
                    (if (/= (cdr a) (cdr b))
                        (> (cdr a) (cdr b))
                      (string< (car a) (car b))))))
      (let ((top5 nil)
            (limit (min 5 (length freq-pairs))))
        (dotimes (i limit)
          (let* ((pair (nth i freq-pairs))
                 (cnt (cdr pair))
                 (pct (if (> non-null 0)
                          (* 100.0 (/ (float cnt) non-null))
                        0.0)))
            (push (list (car pair) cnt pct) top5)))
        (list :row-count row-count
              :non-null-count non-null
              :null-count null-count
              :null-pct null-pct
              :distinct-count distinct-count
              :min (if is-num num-min str-min)
              :max (if is-num num-max str-max)
              :mean num-mean
              :median num-median
              :min-len min-len
              :max-len max-len
              :top-values (nreverse top5))))))

(defun sequ-el-record--format-stat-number (val)
  "Format numeric summary value VAL cleanly for display."
  (cond
   ((null val) "—")
   ((integerp val) (number-to-string val))
   ((floatp val)
    (if (= val (truncate val))
        (format "%.2f" val)
      (format "%.4g" val)))
   (t (format "%s" val))))

(defun sequ-el-record--render-profile (col stats scope &optional no-pop)
  "Render column profile STATS for COL and SCOPE into `*sequ-el profile*'."
  (let* ((name (or (plist-get col :name) ""))
         (rtype (or (plist-get col :raw_type) (plist-get col :kind) "unknown"))
         (kind (or (plist-get col :kind) "unknown"))
         (is-num (sequ-el-results--numeric-kind-p kind))
         (row-count (or (plist-get stats :row-count) 0))
         (non-null (or (plist-get stats :non-null-count) 0))
         (null-count (or (plist-get stats :null-count) 0))
         (null-pct (or (plist-get stats :null-pct) 0.0))
         (distinct (or (plist-get stats :distinct-count) 0))
         (distinct-pct (if (> non-null 0)
                           (* 100.0 (/ (float distinct) non-null))
                         0.0))
         (top-values (plist-get stats :top-values))
         (sep (propertize " | " 'face 'sequ-el-results-separator-face))
         (buf (get-buffer-create sequ-el-profile-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'sequ-el-profile-mode)
        (sequ-el-profile-mode))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq-local header-line-format
                    (propertize
                     (format " Profile: %s (%s) [%s]  [y: yank | q: close]"
                             (sequ-el-results--escape-mode-line name)
                             (sequ-el-results--escape-mode-line rtype)
                             scope)
                     'face 'sequ-el-results-status-face))
        (cl-flet ((row (label val-str &optional face)
                    (insert (propertize (format "%-14s" label)
                                        'face 'sequ-el-results-header-face)
                            sep
                            (propertize val-str 'face (or face 'default))
                            "\n")))
          (insert (propertize "Summary\n" 'face 'sequ-el-results-header-face)
                  (propertize (concat (make-string 14 ?-) "-+-" (make-string 28 ?-) "\n")
                              'face 'sequ-el-results-separator-face))
          (row "Column" (format "%s (%s / %s)" name rtype kind) 'font-lock-type-face)
          (row "Scope" scope 'sequ-el-results-status-face)
          (row "Rows" (number-to-string row-count) 'sequ-el-results-number-face)
          (row "Non-NULL" (number-to-string non-null) 'sequ-el-results-number-face)
          (row "NULLs" (format "%d (%.1f%%)" null-count null-pct)
               (if (> null-count 0) 'sequ-el-results-null-face 'sequ-el-results-number-face))
          (row "Distinct" (format "%d (%.1f%% of non-null)" distinct distinct-pct)
               'sequ-el-results-number-face)
          (if is-num
              (progn
                (row "Min" (sequ-el-record--format-stat-number (plist-get stats :min))
                     'sequ-el-results-number-face)
                (row "Max" (sequ-el-record--format-stat-number (plist-get stats :max))
                     'sequ-el-results-number-face)
                (row "Mean" (sequ-el-record--format-stat-number (plist-get stats :mean))
                     'sequ-el-results-number-face)
                (when (plist-get stats :median)
                  (row "Median" (sequ-el-record--format-stat-number (plist-get stats :median))
                       'sequ-el-results-number-face)))
            (when (plist-get stats :min)
              (row "Min" (format "%s" (plist-get stats :min))
                   (sequ-el-results--face-for-kind kind)))
            (when (plist-get stats :max)
              (row "Max" (format "%s" (plist-get stats :max))
                   (sequ-el-results--face-for-kind kind)))
            (when (plist-get stats :min-len)
              (row "Min Length" (number-to-string (plist-get stats :min-len))
                   'sequ-el-results-number-face))
            (when (plist-get stats :max-len)
              (row "Max Length" (number-to-string (plist-get stats :max-len))
                   'sequ-el-results-number-face))))
        (insert "\n"
                (propertize "Top-5 Frequent Values\n" 'face 'sequ-el-results-header-face)
                (propertize (concat (make-string 24 ?-) "-+-"
                                    (make-string 8 ?-) "-+-"
                                    (make-string 18 ?-) "\n")
                            'face 'sequ-el-results-separator-face))
        (if (null top-values)
            (insert (propertize "(No non-NULL values)\n" 'face 'sequ-el-results-null-face))
          (dolist (entry top-values)
            (let* ((val-str (nth 0 entry))
                   (cnt (nth 1 entry))
                   (pct (nth 2 entry))
                   (fitted (if (> (length val-str) 24)
                               (concat (substring val-str 0 23) "…")
                             val-str))
                   (bar-len (max 1 (round (/ pct 10.0))))
                   (bar (make-string (min 10 bar-len) ?█)))
              (insert (propertize (format "%-24s" fitted)
                                  'face (sequ-el-results--face-for-kind kind))
                      sep
                      (propertize (format "%8d" cnt) 'face 'sequ-el-results-number-face)
                      sep
                      (format "%5.1f%% %s\n" pct bar)))))
        (goto-char (point-min))))
    (unless no-pop
      (display-buffer buf sequ-el-record-display-action))
    buf))

(defun sequ-el-record--quote-sql-ident (name)
  "Double-quote SQL identifier NAME safely."
  (concat "\"" (string-replace "\"" "\"\"" name) "\""))

(defun sequ-el-record--build-server-profile-queries (sql col-name kind)
  "Build (SUMMARY-SQL . TOP5-SQL) aggregate queries wrapping SQL as a subquery."
  (let* ((clean (string-trim-right (string-trim sql) "[ \t\n\r;]+"))
         (qcol (sequ-el-record--quote-sql-ident col-name))
         (is-num (sequ-el-results--numeric-kind-p kind))
         (summary-sql
          (format
           "SELECT COUNT(*) AS total_rows, SUM(CASE WHEN %s IS NULL THEN 1 ELSE 0 END) AS null_count, COUNT(DISTINCT %s) AS distinct_count, MIN(%s) AS min_val, MAX(%s) AS max_val%s FROM (%s) AS _sequ_el_prof"
           qcol qcol qcol qcol
           (if is-num (format ", AVG(%s) AS mean_val" qcol) "")
           clean))
         (top5-sql
          (format
           "SELECT %s AS val, COUNT(*) AS freq FROM (%s) AS _sequ_el_prof WHERE %s IS NOT NULL GROUP BY %s ORDER BY freq DESC, %s ASC LIMIT 5"
           qcol clean qcol qcol qcol)))
    (cons summary-sql top5-sql)))

(defun sequ-el-record--profile-server-side (col slot src-buf &optional no-pop)
  "Run server-side aggregate profile queries for COL using SLOT's SQL."
  (let* ((sql (plist-get slot :sql))
         (conn-id (plist-get slot :conn-id))
         (col-name (plist-get col :name))
         (kind (or (plist-get col :kind) "unknown")))
    (unless (and sql conn-id col-name)
      (user-error "Cannot run server-side profile without SQL and connection metadata"))
    (let* ((queries (sequ-el-record--build-server-profile-queries sql col-name kind))
           (summary-sql (car queries))
           (top5-sql (cdr queries)))
      (sequ-el-rpc-execute
       conn-id summary-sql
       :limit 1
       :buffer src-buf
       :success-fn
       (lambda (sum-res)
         (let* ((rows (plist-get sum-res :rows))
                (row (and (> (length rows) 0) (aref rows 0)))
                (total (or (and row (aref row 0)) 0))
                (nulls (or (and row (aref row 1)) 0))
                (distinct (or (and row (aref row 2)) 0))
                (min-val (and row (aref row 3)))
                (max-val (and row (aref row 4)))
                (mean-val (and row (> (length row) 5) (aref row 5)))
                (non-null (- total nulls))
                (null-pct (if (> total 0) (* 100.0 (/ (float nulls) total)) 0.0)))
           (sequ-el-rpc-execute
            conn-id top5-sql
            :limit 5
            :buffer src-buf
            :success-fn
            (lambda (top-res)
              (let ((top-rows (plist-get top-res :rows))
                    (top5 nil))
                (dotimes (i (length top-rows))
                  (let* ((tr (aref top-rows i))
                         (disp (sequ-el-results--format-cell-value (aref tr 0)))
                         (cnt (or (aref tr 1) 0))
                         (pct (if (> non-null 0)
                                  (* 100.0 (/ (float cnt) non-null))
                                0.0)))
                    (push (list disp cnt pct) top5)))
                (sequ-el-record--render-profile
                 col
                 (list :row-count total
                       :non-null-count non-null
                       :null-count nulls
                       :null-pct null-pct
                       :distinct-count distinct
                       :min min-val
                       :max max-val
                       :mean mean-val
                       :top-values (nreverse top5))
                 "server-side"
                 no-pop)))
            :error-fn
            (lambda (err)
              (message "sequ-el [%s] top-5 profile error: %s"
                       conn-id (or (plist-get err :message) err))))))
       :error-fn
       (lambda (err)
         (message "sequ-el [%s] server-side profile error: %s"
                  conn-id (or (plist-get err :message) err)))))))

;;;###autoload
(defun sequ-el-record-profile-column (&optional server-side no-pop)
  "Profile the column at point (`p' client-side, `C-u p' server-side).
When SERVER-SIDE is non-nil, executes targeted aggregate SQL against the
connection; otherwise computes exact metrics over fetched visible rows.
When NO-POP is non-nil, populates `*sequ-el profile*' without displaying it."
  (interactive "P")
  (let ((cell (sequ-el-results-cell-at-point))
        (col (sequ-el-results-column-at-point)))
    (unless (and cell col)
      (user-error "No column at point to profile"))
    (if server-side
        (let ((slot (sequ-el-results--current-slot)))
          (unless slot
            (user-error "No active history slot for server-side profiling"))
          (sequ-el-record--profile-server-side
           col slot sequ-el-results--source-buffer no-pop))
      (let* ((values (sequ-el-results--visible-column-values (cdr cell)))
             (kind (or (plist-get col :kind) "unknown"))
             (stats (sequ-el-record--compute-profile values kind)))
        (sequ-el-record--render-profile col stats "client-side preview" no-pop)))))

;;; Execution Plan Viewer (`SPC m E' / `C-u SPC m E')

(defun sequ-el-record-display-explain (result meta &optional no-pop)
  "Render `query/explain' RESULT with META into `*sequ-el explain*'.
When NO-POP is non-nil, populate the buffer without displaying it."
  (let* ((plan-text (or (plist-get result :plan_text) ""))
         (exec-ms (or (plist-get result :exec_ms) 0))
         (conn-id (or (plist-get meta :conn-id) "unknown"))
         (analyze (plist-get meta :analyze))
         (sql (or (plist-get meta :sql) ""))
         (buf (get-buffer-create sequ-el-explain-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'sequ-el-explain-mode)
        (sequ-el-explain-mode))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq-local header-line-format
                    (propertize
                     (format " %s [%s] | exec: %s  [y: yank | q: close]"
                             (if analyze "EXPLAIN ANALYZE" "EXPLAIN (estimate)")
                             (sequ-el-results--escape-mode-line conn-id)
                             (sequ-el-results--format-duration exec-ms))
                     'face 'sequ-el-results-status-face))
        (insert plan-text "\n")
        (unless (string-empty-p sql)
          (insert "\n"
                  (propertize "-- Statement\n" 'face 'sequ-el-results-status-face)
                  (propertize sql 'face 'sequ-el-results-status-face)
                  "\n"))
        (goto-char (point-min))))
    (unless no-pop
      (display-buffer buf sequ-el-results-display-buffer-action))
    buf))

(provide 'sequ-el-record)
;;; sequ-el-record.el ends here
