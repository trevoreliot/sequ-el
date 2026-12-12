;;; sequ-el.el --- Fast SQL analytics minor mode for Doom Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, sql, databases

;;; Commentary:
;; `sequ-el-mode' is a lightweight minor mode layered onto `sql-mode' (and
;; `sql-ts-mode') so native folding, font-lock, indentation, and formatters
;; continue working untouched while database execution runs asynchronously
;; in the persistent Python backend via `sequ-el-rpc'.

;;; Code:

(require 'cl-lib)
(require 'pulse)
(require 'sequ-el-rpc)
(require 'sequ-el-results)
(require 'sequ-el-record)
(require 'sequ-el-status)
(require 'sequ-el-capf)
(require 'sequ-el-treemacs)

;; Optional Doom / Evil declarations for warning-free byte-compilation.
(defvar doom-localleader-key)
(defvar doom-localleader-alt-key)
(defvar sql-mode-map)
(defvar sql-ts-mode-map)
(declare-function general-define-key "general" (&rest args))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function auth-source-pass-get "auth-source-pass" (key entry))

(defgroup sequ-el nil
  "Fast SQL analytics and exploration inside `sql-mode'."
  :group 'tools
  :prefix "sequ-el-")

(defcustom sequ-el-connections nil
  "Alist of configured database connections: (CONN-ID . PLIST).
Each PLIST supports:
  :dialect   -- \"sqlite\", \"postgres\", \"mssql\", \"oracle\", or \"fabric\"
                (string or symbol)
  :params    -- plist of dialect connection parameters (e.g. :database, :host)
  :auth      -- plist matching the JSON-RPC AuthConfig schema; values may be
                zero-argument lambdas resolved lazily at connect time
  :schemas   -- optional list of schema name strings (allowlist)
  :read-only -- non-nil to enforce read-only mode on this connection"
  :type '(alist :key-type string :value-type plist)
  :group 'sequ-el)

(defcustom sequ-el-default-limit 500
  "Default preview row limit sent to `query/execute'."
  :type 'integer
  :group 'sequ-el)

(defcustom sequ-el-max-cell-chars 4096
  "Maximum characters per cell before backend wire truncation."
  :type 'integer
  :group 'sequ-el)

(defcustom sequ-el-results-display-function #'sequ-el-results-display
  "Function called with (RESULT META) to display a completed query result.
META is a plist containing `:conn-id', `:sql', `:task-id', `:source-buffer',
`:limit', and `:max-cell-chars'."
  :type 'function
  :group 'sequ-el)

(defcustom sequ-el-confirm-write-keywords
  '("DELETE" "UPDATE" "DROP" "TRUNCATE" "ALTER")
  "SQL verbs requiring `yes-or-no-p' confirmation on writable connections."
  :type '(repeat string)
  :group 'sequ-el)

(defcustom sequ-el-prompt-bind-params t
  "When non-nil, prompt for unbound named SQL parameters before executing."
  :type 'boolean
  :group 'sequ-el)

(defcustom sequ-el-keychain-executable "security"
  "Executable name or path for the macOS Keychain CLI tool."
  :type 'string
  :group 'sequ-el)

(defconst sequ-el--mutating-keywords
  '("INSERT" "UPDATE" "DELETE" "DROP" "TRUNCATE" "ALTER" "CREATE"
    "MERGE" "REPLACE" "GRANT" "REVOKE" "VACUUM" "COPY")
  "SQL verbs blocked unconditionally on `:read-only t' connections.")

(defface sequ-el-eval-flash-face
  '((t :inherit highlight))
  "Face used to momentarily highlight executed SQL statements."
  :group 'sequ-el)

(defvar-local sequ-el-current-connection nil
  "Active `conn_id' string bound to the current SQL buffer.")
(put 'sequ-el-current-connection 'permanent-local t)

(defvar-local sequ-el--last-task-id nil
  "Most recently launched `task_id' from the current SQL buffer.")

(defvar-local sequ-el--param-values nil
  "Per-buffer hash table memorizing last-used bind parameter values.")
(put 'sequ-el--param-values 'permanent-local t)

;;; Credential Helper Wrappers (pass & macOS Keychain)

(defun sequ-el-get-pass-secret (entry &optional key)
  "Fetch secret from Linux `pass' store ENTRY via `auth-source-pass-get'.
KEY defaults to `secret'."
  (require 'auth-source-pass)
  (let ((val (auth-source-pass-get (or key 'secret) entry)))
    (unless val
      (user-error "sequ-el: no pass entry found for `%s' (key %s)"
                  entry (or key 'secret)))
    val))

(defun sequ-el-pass-secret (entry &optional key)
  "Return a lazy zero-arg lambda fetching ENTRY from Linux `pass'.
Intended for `:auth' plists in `sequ-el-connections'."
  (lambda ()
    (sequ-el-get-pass-secret entry key)))

(defun sequ-el-get-keychain-secret (service &optional account)
  "Fetch secret for SERVICE (and optional ACCOUNT) from macOS Keychain."
  (let ((args (append (list "find-generic-password" "-w" "-s" service)
                      (when account (list "-a" account)))))
    (with-temp-buffer
      (let ((exit-code (apply #'call-process
                              sequ-el-keychain-executable nil (list t nil) nil args)))
        (unless (eql exit-code 0)
          (user-error "sequ-el: macOS Keychain lookup failed for service `%s' (exit %s)"
                      service exit-code))
        (string-trim-right (buffer-string) "[\r\n]+")))))

(defun sequ-el-keychain-secret (service &optional account)
  "Return a lazy zero-arg lambda fetching SERVICE from macOS Keychain.
Intended for `:auth' plists in `sequ-el-connections'."
  (lambda ()
    (sequ-el-get-keychain-secret service account)))

;;; File-Local Connection Pinning

(defun sequ-el-detect-pinned-connection ()
  "Parse `-- sequ-el: conn=<id>' within the first 10 lines of the buffer.
Returns the pinned `conn_id' string, or nil if absent."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let ((limit (progn (forward-line 10) (point)))
            (case-fold-search t))
        (goto-char (point-min))
        (when (re-search-forward
               "^[ \t]*--[ \t]*sequ-el:[ \t]*conn=\\([^ \t\r\n;]+\\)"
               limit t)
          (match-string-no-properties 1))))))

;;; Pre-Flight Read-Only & Write Guardrail

(defun sequ-el--top-level-sql-words (sql)
  "Return uppercase top-level (paren-depth 0) SQL words in SQL.
Ignores `--' line comments, nested `/* */' block comments, single/double
quoted strings, and Postgres `$$' / `$tag$' dollar-quoted strings."
  (with-temp-buffer
    (insert sql)
    (let ((limit (point-max))
          (pos (point-min))
          (paren-depth 0)
          (words nil))
      (while (< pos limit)
        (let ((ch (char-after pos))
              (next (and (< (1+ pos) limit) (char-after (1+ pos)))))
          (cond
           ((and (eq ch ?-) (eq next ?-))
            (setq pos (+ pos 2))
            (while (and (< pos limit) (not (eq (char-after pos) ?\n)))
              (setq pos (1+ pos))))
           ((and (eq ch ?/) (eq next ?*))
            (let ((depth 1))
              (setq pos (+ pos 2))
              (while (and (< pos limit) (> depth 0))
                (let ((c1 (char-after pos))
                      (c2 (and (< (1+ pos) limit) (char-after (1+ pos)))))
                  (cond
                   ((and (eq c1 ?/) (eq c2 ?*))
                    (setq depth (1+ depth) pos (+ pos 2)))
                   ((and (eq c1 ?*) (eq c2 ?/))
                    (setq depth (1- depth) pos (+ pos 2)))
                   (t (setq pos (1+ pos))))))))
           ((or (eq ch ?') (eq ch ?\"))
            (let ((q ch)
                  (done nil))
              (setq pos (1+ pos))
              (while (and (< pos limit) (not done))
                (if (eq (char-after pos) q)
                    (if (and (< (1+ pos) limit) (eq (char-after (1+ pos)) q))
                        (setq pos (+ pos 2))
                      (setq pos (1+ pos) done t))
                  (setq pos (1+ pos))))))
           ((and (eq ch ?$) (sequ-el--dollar-quote-tag-at pos))
            (let ((tag (sequ-el--dollar-quote-tag-at pos)))
              (setq pos (+ pos (length tag)))
              (goto-char pos)
              (if (search-forward tag limit t)
                  (setq pos (point))
                (setq pos limit))))
           ((eq ch ?\()
            (setq paren-depth (1+ paren-depth) pos (1+ pos)))
           ((eq ch ?\))
            (setq paren-depth (max 0 (1- paren-depth)) pos (1+ pos)))
           ((and (= paren-depth 0)
                 (or (and (>= ch ?A) (<= ch ?Z))
                     (and (>= ch ?a) (<= ch ?z))
                     (eq ch ?_)))
            (let ((start pos))
              (setq pos (1+ pos))
              (while (and (< pos limit)
                          (let ((c (char-after pos)))
                            (or (and (>= c ?A) (<= c ?Z))
                                (and (>= c ?a) (<= c ?z))
                                (and (>= c ?0) (<= c ?9))
                                (eq c ?_))))
                (setq pos (1+ pos)))
              (push (upcase (buffer-substring-no-properties start pos)) words)))
           (t (setq pos (1+ pos))))))
      (nreverse words))))

(defun sequ-el-detect-mutating-keyword (sql)
  "Return the uppercase mutating SQL verb if SQL mutates data/schema, else nil."
  (let* ((words (sequ-el--top-level-sql-words sql))
         (first (car words)))
    (cond
     ((null first) nil)
     ((member first sequ-el--mutating-keywords) first)
     ((equal first "WITH")
      (cl-loop for w in (cdr words)
               when (member w sequ-el--mutating-keywords) return w
               when (member w '("SELECT" "VALUES" "TABLE")) return nil))
     ((equal first "SET")
      (let ((head (mapconcat #'identity (cl-subseq words 0 (min 6 (length words))) " ")))
        (when (or (string-search "READ WRITE" head)
                  (string-search "DEFAULT_TRANSACTION_READ_ONLY" head))
          "SET")))
     (t nil))))

(defun sequ-el--connection-read-only-p (conn-id)
  "Return non-nil if CONN-ID is configured with `:read-only t'."
  (let ((spec (cdr (assoc conn-id sequ-el-connections))))
    (and spec (plist-get spec :read-only) t)))

(defun sequ-el--check-write-guardrail (sql conn-id)
  "Enforce read-only blocks and writable confirmation prompts for SQL on CONN-ID."
  (when-let* ((kw (sequ-el-detect-mutating-keyword sql)))
    (cond
     ((sequ-el--connection-read-only-p conn-id)
      (user-error "sequ-el: %s statement blocked on read-only connection `%s'"
                  kw conn-id))
     ((member kw sequ-el-confirm-write-keywords)
      (unless (yes-or-no-p (format "sequ-el: execute %s statement on `%s'? "
                                   kw conn-id))
        (user-error "sequ-el: %s statement aborted" kw))))))

;;; Connection Configuration & Lazy Secret Resolution

(defun sequ-el--plist-p (obj)
  "Return non-nil if OBJ is a non-empty keyword plist."
  (and (consp obj)
       (keywordp (car obj))
       (zerop (mod (length obj) 2))))

(defun sequ-el--resolve-value (val)
  "Recursively resolve lazy secret functions in VAL without mutating it."
  (cond
   ((functionp val)
    (funcall val))
   ((sequ-el--plist-p val)
    (let (result)
      (while val
        (let ((k (car val))
              (v (cadr val)))
          (setq result (cons (sequ-el--resolve-value v) (cons k result)))
          (setq val (cddr val))))
      (nreverse result)))
   (t val)))

(defun sequ-el--empty-json-object ()
  "Return an empty hash table that serializes to `{}` via `jsonrpc'."
  (make-hash-table :test #'equal))

(defun sequ-el--build-connect-payload (conn-id &optional spec)
  "Build the JSON-RPC `connection/connect' payload plist for CONN-ID.
If SPEC is nil, look up CONN-ID in `sequ-el-connections'.
Any function values inside `:auth' or `:params' are invoked lazily here
and never written back to `sequ-el-connections'."
  (let* ((entry (or spec (cdr (assoc conn-id sequ-el-connections))))
         (raw-dialect (plist-get entry :dialect))
         (raw-params (plist-get entry :params))
         (raw-auth (plist-get entry :auth))
         (schemas (plist-get entry :schemas))
         (read-only (plist-get entry :read-only)))
    (unless entry
      (user-error "Unknown sequ-el connection: %s" conn-id))
    (unless raw-dialect
      (user-error "Connection `%s' is missing required :dialect" conn-id))
    (let ((dialect (downcase (if (symbolp raw-dialect)
                                 (symbol-name raw-dialect)
                               raw-dialect)))
          (resolved-params (if raw-params
                               (sequ-el--resolve-value raw-params)
                             (sequ-el--empty-json-object)))
          (resolved-auth (if raw-auth
                             (sequ-el--resolve-value raw-auth)
                           (list :type "none"))))
      (list :conn_id conn-id
            :dialect dialect
            :params resolved-params
            :auth resolved-auth
            :schemas (when schemas (vconcat schemas))
            :read_only (if read-only t :json-false)))))

;;; SQL Statement Boundary Detection

(defun sequ-el--dollar-quote-tag-at (pos)
  "If a Postgres dollar-quote delimiter starts at POS, return it; else nil.
Matches `$$' or `$tag$' where tag matches `[A-Za-z_][A-Za-z0-9_]*'."
  (save-excursion
    (goto-char pos)
    (when (looking-at "\\$\\(?:[A-Za-z_][A-Za-z0-9_]*\\)?\\$")
      (match-string-no-properties 0))))

(defun sequ-el--scan-statements (&optional beg end)
  "Scan SQL statements between BEG and END (default full buffer).
Respects single-quoted strings (with `''` escapes), double-quoted identifiers
(with `\"\"` escapes), `--` line comments, nested `/* */` block comments,
and Postgres `$$` / `$tag$` dollar-quoted strings.

Returns a list of plists:
  (:seg-start POS :seg-end POS :start CODE-START :end CODE-END)
omitting segments that contain only whitespace or comments."
  (let ((limit (or end (point-max)))
        (pos (or beg (point-min)))
        (seg-start (or beg (point-min)))
        (code-start nil)
        (code-end nil)
        (stmts nil))
    (while (< pos limit)
      (let ((ch (char-after pos))
            (next (and (< (1+ pos) limit) (char-after (1+ pos)))))
        (cond
         ;; Line comment: -- ... \n
         ((and (eq ch ?-) (eq next ?-))
          (setq pos (+ pos 2))
          (while (and (< pos limit) (not (eq (char-after pos) ?\n)))
            (setq pos (1+ pos))))

         ;; Block comment (supports nesting): /* ... */
         ((and (eq ch ?/) (eq next ?*))
          (let ((depth 1))
            (setq pos (+ pos 2))
            (while (and (< pos limit) (> depth 0))
              (let ((c1 (char-after pos))
                    (c2 (and (< (1+ pos) limit) (char-after (1+ pos)))))
                (cond
                 ((and (eq c1 ?/) (eq c2 ?*))
                  (setq depth (1+ depth)
                        pos (+ pos 2)))
                 ((and (eq c1 ?*) (eq c2 ?/))
                  (setq depth (1- depth)
                        pos (+ pos 2)))
                 (t
                  (setq pos (1+ pos))))))))

         ;; Single-quoted string or double-quoted identifier
         ((or (eq ch ?') (eq ch ?\"))
          (let ((quote-char ch))
            (unless code-start (setq code-start pos))
            (setq pos (1+ pos))
            (let ((done nil))
              (while (and (< pos limit) (not done))
                (if (eq (char-after pos) quote-char)
                    (if (and (< (1+ pos) limit)
                             (eq (char-after (1+ pos)) quote-char))
                        (setq pos (+ pos 2))
                      (setq pos (1+ pos)
                            done t))
                  (setq pos (1+ pos)))))
            (setq code-end pos)))

         ;; Postgres dollar-quoted string: $$...$$ or $tag$...$tag$
         ((and (eq ch ?$) (sequ-el--dollar-quote-tag-at pos))
          (let* ((tag (sequ-el--dollar-quote-tag-at pos))
                 (tag-len (length tag)))
            (unless code-start (setq code-start pos))
            (setq pos (+ pos tag-len))
            (save-excursion
              (goto-char pos)
              (if (search-forward tag limit t)
                  (setq pos (point))
                (setq pos limit)))
            (setq code-end pos)))

         ;; Top-level statement terminator
         ((eq ch ?\;)
          (when (and code-start code-end)
            (push (list :seg-start seg-start
                        :seg-end pos
                        :start code-start
                        :end code-end)
                  stmts))
          (setq pos (1+ pos)
                seg-start pos
                code-start nil
                code-end nil))

         ;; Whitespace
         ((memq ch '(?\s ?\t ?\n ?\r ?\f))
          (setq pos (1+ pos)))

         ;; Ordinary SQL code character
         (t
          (unless code-start (setq code-start pos))
          (setq pos (1+ pos)
                code-end pos)))))
    (when (and code-start code-end)
      (push (list :seg-start seg-start
                  :seg-end limit
                  :start code-start
                  :end code-end)
            stmts))
    (nreverse stmts)))

(defun sequ-el--line-end-at (pos)
  "Return the line-end position for POS in the current buffer."
  (save-excursion
    (goto-char pos)
    (line-end-position)))

(defun sequ-el-statement-bounds-at-point (&optional pos)
  "Return (START . END) bounds of the SQL statement at POS (default `point').
Returns nil if the buffer contains no executable SQL statements."
  (let* ((pt (or pos (point)))
         (stmts (sequ-el--scan-statements))
         (direct nil)
         (same-line-trailing nil)
         (segment-match nil)
         (last-before nil))
    (dolist (stmt stmts)
      (let ((start (plist-get stmt :start))
            (end (plist-get stmt :end))
            (seg-start (plist-get stmt :seg-start))
            (seg-end (plist-get stmt :seg-end)))
        (when (and (not direct) (<= start pt) (<= pt end))
          (setq direct (cons start end)))
        (when (and (< end pt)
                   (<= pt (sequ-el--line-end-at seg-end)))
          (setq same-line-trailing (cons start end)))
        (when (and (not segment-match) (<= seg-start pt) (<= pt seg-end))
          (setq segment-match (cons start end)))
        (when (<= start pt)
          (setq last-before (cons start end)))))
    (or direct same-line-trailing segment-match last-before)))

(defun sequ-el-statement-at-point (&optional pos)
  "Return the SQL statement string at POS (default `point'), or nil."
  (when-let* ((bounds (sequ-el-statement-bounds-at-point pos)))
    (buffer-substring-no-properties (car bounds) (cdr bounds))))

;;; Bind Parameter Extraction & Prompting

(defun sequ-el--ident-char-p (ch)
  "Return non-nil if character CH is an ASCII identifier char [A-Za-z0-9_]."
  (and ch
       (or (and (>= ch ?A) (<= ch ?Z))
           (and (>= ch ?a) (<= ch ?z))
           (and (>= ch ?0) (<= ch ?9))
           (eq ch ?_))))

(defun sequ-el--ident-start-p (ch)
  "Return non-nil if character CH can start an identifier [A-Za-z_]."
  (and ch
       (or (and (>= ch ?A) (<= ch ?Z))
           (and (>= ch ?a) (<= ch ?z))
           (eq ch ?_))))

(defun sequ-el-extract-bind-params (sql)
  "Extract unique named bind parameters (:p, @p, %(p)s) from SQL in order.
Ignores Postgres casts (`::type'), assignment (`:='), T-SQL globals (`@@var'),
string literals, quoted identifiers, comments, and `$$' dollar quotes."
  (let ((n (length sql))
        (i 0)
        (seen (make-hash-table :test #'equal))
        (names nil))
    (cl-flet ((record (name)
                (unless (gethash name seen)
                  (puthash name t seen)
                  (push name names))))
      (while (< i n)
        (let ((ch (aref sql i))
              (nxt (and (< (1+ i) n) (aref sql (1+ i))))
              (prev (and (> i 0) (aref sql (1- i)))))
          (cond
           ;; Line comment: -- ... \n
           ((and (eq ch ?-) (eq nxt ?-))
            (setq i (+ i 2))
            (while (and (< i n) (not (eq (aref sql i) ?\n)))
              (setq i (1+ i))))
           ;; Block comment (nested): /* ... */
           ((and (eq ch ?/) (eq nxt ?*))
            (let ((depth 1))
              (setq i (+ i 2))
              (while (and (< i n) (> depth 0))
                (cond
                 ((and (< (1+ i) n) (eq (aref sql i) ?/) (eq (aref sql (1+ i)) ?*))
                  (setq depth (1+ depth) i (+ i 2)))
                 ((and (< (1+ i) n) (eq (aref sql i) ?*) (eq (aref sql (1+ i)) ?/))
                  (setq depth (1- depth) i (+ i 2)))
                 (t (setq i (1+ i)))))))
           ;; Single/double quoted string
           ((or (eq ch ?') (eq ch ?\"))
            (let ((q ch)
                  (done nil))
              (setq i (1+ i))
              (while (and (< i n) (not done))
                (if (eq (aref sql i) q)
                    (if (and (< (1+ i) n) (eq (aref sql (1+ i)) q))
                        (setq i (+ i 2))
                      (setq i (1+ i) done t))
                  (setq i (1+ i))))))
           ;; Dollar-quoted string
           ((and (eq ch ?$)
                 (string-match "\\$\\(?:[A-Za-z_][A-Za-z0-9_]*\\)?\\$" sql i)
                 (= (match-beginning 0) i))
            (let* ((tag (match-string 0 sql))
                   (close (string-search tag sql (+ i (length tag)))))
              (setq i (if close (+ close (length tag)) n))))
           ;; :param
           ((eq ch ?:)
            (cond
             ((or (eq nxt ?:) (eq nxt ?=))
              (setq i (+ i 2)))
             ((and (not (eq prev ?:))
                   (not (sequ-el--ident-char-p prev))
                   (sequ-el--ident-start-p nxt))
              (let ((start (1+ i)))
                (setq i (+ i 2))
                (while (and (< i n) (sequ-el--ident-char-p (aref sql i)))
                  (setq i (1+ i)))
                (record (substring sql start i))))
             (t (setq i (1+ i)))))
           ;; @param
           ((eq ch ?@)
            (cond
             ((eq nxt ?@)
              (setq i (+ i 2))
              (while (and (< i n) (sequ-el--ident-char-p (aref sql i)))
                (setq i (1+ i))))
             ((and (not (eq prev ?@))
                   (not (sequ-el--ident-char-p prev))
                   (sequ-el--ident-start-p nxt))
              (let ((start (1+ i)))
                (setq i (+ i 2))
                (while (and (< i n) (sequ-el--ident-char-p (aref sql i)))
                  (setq i (1+ i)))
                (record (substring sql start i))))
             (t (setq i (1+ i)))))
           ;; %(param)s
           ((and (eq ch ?%)
                 (string-match "%(\\([A-Za-z_][A-Za-z0-9_]*\\))s" sql i)
                 (= (match-beginning 0) i))
            (record (match-string 1 sql))
            (setq i (match-end 0)))
           (t (setq i (1+ i)))))))
    (nreverse names)))

(defun sequ-el--parse-param-value (raw)
  "Convert minibuffer parameter string RAW into a typed JSON-RPC value.
`NULL' maps to nil, non-leading-zero integers/floats map to numbers,
and everything else stays a string."
  (cond
   ((string= raw "NULL") nil)
   ((string-match-p "\\`-?\\(?:0\\|[1-9][0-9]*\\)\\'" raw)
    (string-to-number raw))
   ((string-match-p "\\`-?\\(?:0\\|[1-9][0-9]*\\)\\.[0-9]+\\'" raw)
    (string-to-number raw))
   (t raw)))

(defun sequ-el--collect-bind-params (sql &optional buffer)
  "Prompt for any named bind parameters in SQL with per-buffer value memory.
Returns a string-keyed hash table of typed values, or nil if none."
  (when sequ-el-prompt-bind-params
    (let ((names (sequ-el-extract-bind-params sql)))
      (when names
        (let ((mem-buf (if (buffer-live-p buffer) buffer (current-buffer)))
              (bound (make-hash-table :test #'equal)))
          (with-current-buffer mem-buf
            (unless (hash-table-p sequ-el--param-values)
              (setq sequ-el--param-values (make-hash-table :test #'equal)))
            (dolist (name names)
              (let* ((prev (gethash name sequ-el--param-values))
                     (prompt (if prev
                                 (format "Bind %s [%s]: " name prev)
                               (format "Bind %s: " name)))
                     (raw (read-string prompt nil nil prev)))
                (puthash name raw sequ-el--param-values)
                (puthash name (sequ-el--parse-param-value raw) bound))))
          bound)))))

;;; Execution & Feedback

(defun sequ-el--flash-region (start end)
  "Momentarily highlight the executed SQL region from START to END."
  (when (and start end (< start end))
    (pulse-momentary-highlight-region start end 'sequ-el-eval-flash-face)))

(defun sequ-el--display-results-fallback (result meta)
  "Minimal fallback result summary before `sequ-el-results' is loaded.
RESULT is the `query/execute' JSON-RPC plist; META carries context."
  (let ((row-count (or (plist-get result :row_count) 0))
        (has-more (eq (plist-get result :has_more) t))
        (exec-ms (or (plist-get result :exec_ms) 0))
        (fetch-ms (or (plist-get result :fetch_ms) 0))
        (conn-id (plist-get meta :conn-id)))
    (message "sequ-el [%s]: %d%s rows (exec: %dms, fetch: %dms)"
             conn-id row-count (if has-more "+" "") exec-ms fetch-ms)))

(defun sequ-el--handle-query-error (err conn-id)
  "Display a clean message for a `query/execute' JSON-RPC error ERR."
  (let ((code (plist-get err :code))
        (msg (or (plist-get err :message) "Unknown RPC error")))
    (if (eql code -32004)
        (message "sequ-el [%s]: query cancelled" conn-id)
      (message "sequ-el [%s] error (%s): %s" conn-id (or code "?") msg))))

(defun sequ-el--execute-sql (sql &optional start end)
  "Execute SQL against `sequ-el-current-connection', flashing START..END."
  (unless sequ-el-current-connection
    (user-error "No active sequ-el connection; run `sequ-el-connect' first"))
  (let ((trimmed (string-trim sql))
        (conn-id sequ-el-current-connection))
    (when (string-empty-p trimmed)
      (user-error "No SQL statement to execute"))
    (sequ-el--check-write-guardrail trimmed conn-id)
    (let* ((src-buf (current-buffer))
           (bind-params (sequ-el--collect-bind-params trimmed src-buf))
           (task-id nil))
      (sequ-el--flash-region start end)
      (setq task-id
            (sequ-el-rpc-execute
             conn-id trimmed
             :limit sequ-el-default-limit
             :max-cell-chars sequ-el-max-cell-chars
             :params bind-params
             :buffer src-buf
             :success-fn (lambda (result)
                           (funcall sequ-el-results-display-function
                                    result
                                    (list :conn-id conn-id
                                          :sql trimmed
                                          :params bind-params
                                          :task-id task-id
                                          :source-buffer src-buf
                                          :limit sequ-el-default-limit
                                          :max-cell-chars sequ-el-max-cell-chars)))
             :error-fn (lambda (err)
                         (sequ-el--handle-query-error err conn-id))))
      (setq sequ-el--last-task-id task-id)
      task-id)))

;;; Interactive Commands

(defun sequ-el--hydrate-schema-from-cache (conn-id)
  "Hydrate in-memory CAPF cache for CONN-ID from local SQLite via `schema/get'."
  (sequ-el-rpc-schema-get
   conn-id
   :success-fn (lambda (result)
                 (sequ-el-capf-hydrate
                  conn-id
                  (plist-get result :schemas)
                  (plist-get result :updated_at)))
   :error-fn (lambda (err)
               (message "sequ-el [%s]: failed to read schema cache: %s"
                        conn-id (or (plist-get err :message) err)))))

;;;###autoload
(defun sequ-el-refresh-schema (&optional conn-id)
  "Refresh cached database schema for CONN-ID (defaults to active connection).
Respects the `:schemas' allowlist configured in `sequ-el-connections'."
  (interactive)
  (let* ((target (or conn-id sequ-el-current-connection))
         (spec (and target (cdr (assoc target sequ-el-connections))))
         (schemas (plist-get spec :schemas))
         (src-buf (current-buffer)))
    (unless target
      (user-error "No active sequ-el connection; run `sequ-el-connect' first"))
    (sequ-el-rpc-schema-refresh
     target
     :schemas schemas
     :buffer src-buf
     :success-fn (lambda (result)
                   (sequ-el-capf-hydrate target (plist-get result :schemas))
                   (message "sequ-el [%s]: refreshed schema (%d objects, %d columns in %dms)"
                            target
                            (or (plist-get result :table_count) 0)
                            (or (plist-get result :column_count) 0)
                            (or (plist-get result :elapsed_ms) 0)))
     :error-fn (lambda (err)
                 (if (eql (plist-get err :code) -32004)
                     (message "sequ-el [%s]: schema refresh cancelled" target)
                   (message "sequ-el [%s]: schema refresh failed: %s"
                            target (or (plist-get err :message) err)))))))

;;;###autoload
(defun sequ-el-connect (&optional conn-id)
  "Connect (or switch) the current buffer to CONN-ID from `sequ-el-connections'."
  (interactive)
  (unless sequ-el-connections
    (user-error "No connections defined in `sequ-el-connections'"))
  (let* ((chosen (or conn-id
                     (completing-read "sequ-el connection: "
                                      (mapcar #'car sequ-el-connections)
                                      nil t)))
         (payload (sequ-el--build-connect-payload chosen))
         (buf (current-buffer)))
    (sequ-el-rpc-connect
     payload
     :success-fn (lambda (result)
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (setq sequ-el-current-connection chosen)))
                   (if (eq (plist-get result :cache_present) t)
                       (sequ-el--hydrate-schema-from-cache chosen)
                     (sequ-el-refresh-schema chosen))
                   (message "sequ-el: connected to %s (%s)"
                            chosen
                            (or (plist-get result :server_version) "ok")))
     :error-fn (lambda (err)
                 (message "sequ-el: failed to connect to %s: %s"
                          chosen
                          (or (plist-get err :message) err))))))

;;;###autoload
(defun sequ-el-disconnect (&optional conn-id)
  "Disconnect CONN-ID (defaults to `sequ-el-current-connection')."
  (interactive)
  (let ((target (or conn-id sequ-el-current-connection))
        (buf (current-buffer)))
    (unless target
      (user-error "No active sequ-el connection to disconnect"))
    (sequ-el-rpc-disconnect
     target
     :success-fn (lambda (_result)
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (when (equal sequ-el-current-connection target)
                         (setq sequ-el-current-connection nil))))
                   (message "sequ-el: disconnected %s" target))
     :error-fn (lambda (err)
                 (message "sequ-el: failed to disconnect %s: %s"
                          target
                          (or (plist-get err :message) err))))))

;;;###autoload
(defun sequ-el-execute-at-point ()
  "Execute the SQL statement at point."
  (interactive)
  (let ((bounds (sequ-el-statement-bounds-at-point)))
    (unless bounds
      (user-error "No SQL statement found at point"))
    (sequ-el--execute-sql
     (buffer-substring-no-properties (car bounds) (cdr bounds))
     (car bounds)
     (cdr bounds))))

;;;###autoload
(defun sequ-el-execute-region (start end)
  "Execute the SQL in the active region between START and END."
  (interactive "r")
  (sequ-el--execute-sql
   (buffer-substring-no-properties start end)
   start
   end))

;;;###autoload
(defun sequ-el-execute-buffer ()
  "Execute the entire SQL buffer."
  (interactive)
  (sequ-el--execute-sql
   (buffer-substring-no-properties (point-min) (point-max))
   (point-min)
   (point-max)))

;;;###autoload
(defun sequ-el-explain (&optional analyze no-pop)
  "Display the dialect-aware execution plan for the statement at point (`SPC m E').
With prefix argument ANALYZE (`C-u SPC m E'), prompts for confirmation and runs
EXPLAIN ANALYZE (actually executing the query to gather runtime statistics).
When NO-POP is non-nil, populates `*sequ-el explain*' without displaying it."
  (interactive "P")
  (unless sequ-el-current-connection
    (user-error "No active sequ-el connection; run `sequ-el-connect' first"))
  (let* ((conn-id sequ-el-current-connection)
         (bounds (if (use-region-p)
                     (cons (region-beginning) (region-end))
                   (sequ-el-statement-bounds-at-point))))
    (unless bounds
      (user-error "No SQL statement found to explain"))
    (let ((trimmed (string-trim (buffer-substring-no-properties (car bounds) (cdr bounds)))))
      (when (string-empty-p trimmed)
        (user-error "No SQL statement found to explain"))
      (when analyze
        (sequ-el--check-write-guardrail trimmed conn-id)
        (unless (yes-or-no-p
                 (format "sequ-el: EXPLAIN ANALYZE will execute this query on `%s'. Continue? "
                         conn-id))
          (user-error "sequ-el: EXPLAIN ANALYZE aborted")))
      (sequ-el--flash-region (car bounds) (cdr bounds))
      (let* ((src-buf (current-buffer))
             (task-id
              (sequ-el-rpc-explain
               conn-id trimmed
               :analyze (and analyze t)
               :buffer src-buf
               :success-fn (lambda (result)
                             (sequ-el-record-display-explain
                              result
                              (list :conn-id conn-id
                                    :sql trimmed
                                    :analyze (and analyze t))
                              no-pop))
               :error-fn (lambda (err)
                           (sequ-el--handle-query-error err conn-id)))))
        (setq sequ-el--last-task-id task-id)
        task-id))))

;;;###autoload
(defun sequ-el-export (&optional fmt scope path delimiter)
  "Export query results on the backend (`SPC m x' in SQL, `x' in grid).
Prompts for format (csv, txt, xlsx, pkl, parquet), scope (full vs. preview),
and output path.  Streams directly from a short-lived worker connection."
  (interactive)
  (let* ((in-results (derived-mode-p 'sequ-el-results-mode))
         (slot (when in-results (sequ-el-results--current-slot)))
         (conn-id (if in-results
                      (plist-get slot :conn-id)
                    sequ-el-current-connection))
         (sql (cond
               (in-results (plist-get slot :sql))
               ((use-region-p)
                (buffer-substring-no-properties (region-beginning) (region-end)))
               (t (sequ-el-statement-at-point))))
         (src-buf (if in-results
                      (or sequ-el-results--source-buffer (current-buffer))
                    (current-buffer))))
    (unless conn-id
      (user-error "No active sequ-el connection; run `sequ-el-connect' first"))
    (unless (and sql (not (string-empty-p (string-trim sql))))
      (user-error "No SQL statement available to export"))
    (let* ((trimmed (string-trim sql))
           (_ (sequ-el--check-write-guardrail trimmed conn-id))
           (chosen-fmt (or fmt
                           (completing-read
                            "Export format: "
                            '("csv" "txt" "xlsx" "pkl" "parquet")
                            nil t nil nil "csv")))
           (chosen-delim (or delimiter
                             (when (equal chosen-fmt "txt")
                               (let ((d (read-string "Delimiter (default TAB): ")))
                                 (if (string-empty-p d) "\t" d)))))
           (chosen-scope (or scope
                             (completing-read
                              "Export scope: "
                              '("full" "preview")
                              nil t nil nil "full")))
           (limit (if (equal chosen-scope "preview")
                      (or (and slot (plist-get slot :limit))
                          sequ-el-default-limit)
                    nil))
           (default-file (format "export.%s" chosen-fmt))
           (chosen-path (or path
                            (read-file-name
                             (format "Export %s to: " chosen-fmt)
                             nil nil nil default-file)))
           (bind-params (or (and in-results (plist-get slot :params))
                            (sequ-el--collect-bind-params trimmed src-buf)))
           (task-id (sequ-el-rpc-export
                     conn-id trimmed chosen-path chosen-fmt
                     :delimiter chosen-delim
                     :limit limit
                     :params bind-params
                     :buffer src-buf
                     :success-fn (lambda (result)
                                   (message "sequ-el [%s]: exported %d rows (%d bytes) to %s (%.2fs)"
                                            conn-id
                                            (or (plist-get result :row_count) 0)
                                            (or (plist-get result :bytes_written) 0)
                                            (or (plist-get result :path) chosen-path)
                                            (/ (float (or (plist-get result :elapsed_ms) 0)) 1000.0)))
                     :error-fn (lambda (err)
                                 (if (eql (plist-get err :code) -32004)
                                     (message "sequ-el [%s]: export cancelled" conn-id)
                                   (message "sequ-el [%s] export error: %s"
                                            conn-id (or (plist-get err :message) err)))))))
      (setq sequ-el--last-task-id task-id)
      task-id)))

;;;###autoload
(defun sequ-el-cancel-task (&optional task-id)
  "Cancel TASK-ID, or the active task for the current buffer."
  (interactive)
  (let* ((active (sequ-el-rpc-active-tasks))
         (target (or task-id
                     (and sequ-el--last-task-id
                          (cl-find sequ-el--last-task-id active
                                   :key (lambda (x) (plist-get x :task-id))
                                   :test #'equal)
                          sequ-el--last-task-id)
                     (and (= (length active) 1)
                          (plist-get (car active) :task-id))
                     (and (> (length active) 1)
                          (completing-read
                           "Cancel sequ-el task: "
                           (mapcar (lambda (x) (plist-get x :task-id)) active)
                           nil t)))))
    (if (not target)
        (message "sequ-el: no active tasks to cancel")
      (sequ-el-status-mark-cancelling target)
      (sequ-el-rpc-cancel
       target
       :success-fn (lambda (result)
                     (if (eq (plist-get result :cancelled) t)
                         (message "sequ-el: cancellation requested for %s" target)
                       (message "sequ-el: task %s already finished" target)))
       :error-fn (lambda (err)
                   (message "sequ-el: failed to cancel %s: %s"
                            target
                            (or (plist-get err :message) err)))))))

;;; Minor Mode & Keybindings

(defvar sequ-el-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-s") #'sequ-el-connect)
    (define-key map (kbd "C-c C-c") #'sequ-el-execute-at-point)
    (define-key map (kbd "C-c C-r") #'sequ-el-execute-region)
    (define-key map (kbd "C-c C-b") #'sequ-el-execute-buffer)
    (define-key map (kbd "C-c C-k") #'sequ-el-cancel-task)
    (define-key map (kbd "C-c T") #'sequ-el-task-drawer)
    (define-key map (kbd "C-c E") #'sequ-el-explain)
    (define-key map (kbd "C-c x") #'sequ-el-export)
    (define-key map (kbd "C-c R") #'sequ-el-refresh-schema)
    (define-key map (kbd "C-c t") #'sequ-el-explorer-toggle)
    (define-key map (kbd "C-c f") #'sequ-el-find-table)
    map)
  "Keymap for `sequ-el-mode'.")

(defvar sequ-el-localleader-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "c") #'sequ-el-connect)
    (define-key map (kbd "e") #'sequ-el-execute-at-point)
    (define-key map (kbd "r") #'sequ-el-execute-region)
    (define-key map (kbd "b") #'sequ-el-execute-buffer)
    (define-key map (kbd "E") #'sequ-el-explain)
    (define-key map (kbd "x") #'sequ-el-export)
    (define-key map (kbd "k") #'sequ-el-cancel-task)
    (define-key map (kbd "T") #'sequ-el-task-drawer)
    (define-key map (kbd "R") #'sequ-el-refresh-schema)
    (define-key map (kbd "t") #'sequ-el-explorer-toggle)
    (define-key map (kbd "f") #'sequ-el-find-table)
    map)
  "Localleader keymap for Doom Emacs bindings (`SPC m ...').")

;;;###autoload
(define-minor-mode sequ-el-mode
  "Minor mode for fast SQL analytics in `sql-mode' and `sql-ts-mode'."
  :lighter " sequ-el"
  :keymap sequ-el-mode-map
  :group 'sequ-el
  (if sequ-el-mode
      (progn
        (add-hook 'completion-at-point-functions #'sequ-el-capf nil t)
        (when (null sequ-el-current-connection)
          (when-let* ((pinned (sequ-el-detect-pinned-connection)))
            (setq sequ-el-current-connection pinned))))
    (remove-hook 'completion-at-point-functions #'sequ-el-capf t)))

(defun sequ-el-setup-doom-keybindings ()
  "Bind `sequ-el-localleader-map' under Doom's localleader in SQL modes.
Safe to call in both Doom and vanilla Emacs."
  (when (boundp 'doom-localleader-key)
    (let ((maps (delq nil (list (and (boundp 'sql-mode-map) 'sql-mode-map)
                                (and (boundp 'sql-ts-mode-map) 'sql-ts-mode-map)))))
      (cond
       ((and maps (fboundp 'general-define-key))
        (general-define-key
         :states '(normal visual motion)
         :keymaps maps
         :prefix doom-localleader-key
         "c" #'sequ-el-connect
         "e" #'sequ-el-execute-at-point
         "r" #'sequ-el-execute-region
         "b" #'sequ-el-execute-buffer
         "E" #'sequ-el-explain
         "x" #'sequ-el-export
         "k" #'sequ-el-cancel-task
         "T" #'sequ-el-task-drawer
         "R" #'sequ-el-refresh-schema
         "t" #'sequ-el-explorer-toggle
         "f" #'sequ-el-find-table)
        (when (boundp 'doom-localleader-alt-key)
          (general-define-key
           :states '(insert emacs)
           :keymaps maps
           :prefix doom-localleader-alt-key
           "c" #'sequ-el-connect
           "e" #'sequ-el-execute-at-point
           "r" #'sequ-el-execute-region
           "b" #'sequ-el-execute-buffer
           "E" #'sequ-el-explain
           "x" #'sequ-el-export
           "k" #'sequ-el-cancel-task
           "T" #'sequ-el-task-drawer
           "R" #'sequ-el-refresh-schema
           "t" #'sequ-el-explorer-toggle
           "f" #'sequ-el-find-table)))
       ((and maps (fboundp 'evil-define-key*))
        (dolist (m maps)
          (evil-define-key* '(normal visual motion) (symbol-value m)
            (kbd doom-localleader-key) sequ-el-localleader-map)))))))

(add-hook 'sql-mode-hook #'sequ-el-mode)
(add-hook 'sql-ts-mode-hook #'sequ-el-mode)

(with-eval-after-load 'sql
  (sequ-el-setup-doom-keybindings))

(with-eval-after-load 'evil
  (sequ-el-setup-doom-keybindings))

(provide 'sequ-el)
;;; sequ-el.el ends here
