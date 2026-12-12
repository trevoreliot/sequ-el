;;; sequ-el-capf.el --- Zero-IPC Corfu CAPF with alias & CTE resolution -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Zero-latency, zero-IPC completion-at-point function (`sequ-el-capf') backed
;; strictly by an in-memory Elisp hash-table cache hydrated from `schema/get'
;; or `schema/refresh'.  Supports `schema.' -> tables/views,
;; `schema.table.' -> columns, and `alias.' / `cte.' -> columns with Corfu-ready
;; data-type annotations.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'sequ-el-rpc)

(defvar sequ-el-current-connection)
(declare-function sequ-el-statement-at-point "sequ-el" (&optional pos))

(defgroup sequ-el-capf nil
  "Autocomplete and in-memory schema cache settings for sequ-el."
  :group 'sequ-el
  :prefix "sequ-el-capf-")

(defcustom sequ-el-schema-updated-hook nil
  "Hook run with (CONN-ID) whenever the in-memory schema cache is hydrated."
  :type 'hook
  :group 'sequ-el-capf)

(defvar sequ-el-capf--cache (make-hash-table :test #'equal)
  "Map from `conn_id' string to hydrated in-memory schema cache plist.")

(defconst sequ-el-capf--stop-keywords
  (let ((ht (make-hash-table :test #'equal)))
    (dolist (kw '("WHERE" "ON" "USING" "JOIN" "INNER" "LEFT" "RIGHT" "FULL"
                  "CROSS" "OUTER" "NATURAL" "GROUP" "ORDER" "HAVING" "LIMIT"
                  "OFFSET" "FETCH" "UNION" "INTERSECT" "EXCEPT" "SET" "VALUES"
                  "INTO" "RETURNING" "WINDOW" "QUALIFY" "FOR" "AND" "OR" "NOT"
                  "WHEN" "THEN" "ELSE" "END" "SELECT" "FROM" "WITH" "AS"
                  "LATERAL" "DISTINCT" "ALL" "CASE" "IN" "IS" "NULL" "TRUE"
                  "FALSE" "BY" "ASC" "DESC" "NULLS" "FIRST" "LAST" "RECURSIVE"))
      (puthash kw t ht))
    ht)
  "SQL keywords that cannot serve as implicit table or column aliases.")

;;; In-Memory Schema Cache Hydration

(defun sequ-el-capf--key-to-string (key)
  "Convert keyword, symbol, or string KEY to a plain string name."
  (cond
   ((stringp key) key)
   ((keywordp key) (substring (symbol-name key) 1))
   ((symbolp key) (symbol-name key))
   (t (format "%s" key))))

(defun sequ-el-capf--iter-object (obj fn)
  "Call FN with (KEY-STR VALUE) for every entry in plist, hash-table, or alist OBJ."
  (cond
   ((null obj) nil)
   ((hash-table-p obj)
    (maphash (lambda (k v) (funcall fn (sequ-el-capf--key-to-string k) v)) obj))
   ((and (consp obj) (keywordp (car obj)))
    (let ((tail obj))
      (while tail
        (funcall fn (sequ-el-capf--key-to-string (car tail)) (cadr tail))
        (setq tail (cddr tail)))))
   ((and (consp obj) (consp (car obj)))
    (dolist (pair obj)
      (funcall fn (sequ-el-capf--key-to-string (car pair)) (cdr pair))))))

(defun sequ-el-capf--seq-to-list (seq)
  "Convert vector or list SEQ to a list."
  (cond
   ((null seq) nil)
   ((vectorp seq) (append seq nil))
   ((listp seq) seq)
   (t nil)))

(defun sequ-el-capf--normalize-column (col)
  "Normalize a column plist/alist into canonical (:name :raw-type :kind :nullable)."
  (if (and (consp col) (keywordp (car col)))
      (list :name (or (plist-get col :name) "")
            :raw-type (or (plist-get col :raw_type) (plist-get col :raw-type) "UNKNOWN")
            :kind (or (plist-get col :kind) "unknown")
            :nullable (not (memq (plist-get col :nullable) '(nil :json-false))))
    (list :name (or (cdr (assoc "name" col)) "")
          :raw-type (or (cdr (assoc "raw_type" col)) "UNKNOWN")
          :kind (or (cdr (assoc "kind" col)) "unknown")
          :nullable (not (memq (cdr (assoc "nullable" col)) '(nil :json-false))))))

(defun sequ-el-capf--normalize-function (fn-spec)
  "Normalize a function plist into (:name :arguments :return-type)."
  (list :name (or (plist-get fn-spec :name) "")
        :arguments (or (plist-get fn-spec :arguments) "")
        :return-type (or (plist-get fn-spec :return_type)
                         (plist-get fn-spec :return-type)
                         "")))

(defun sequ-el-capf-hydrate (conn-id schemas &optional updated-at)
  "Hydrate in-memory Elisp hash-table cache for CONN-ID from SCHEMAS payload.
SCHEMAS is the `:schemas' value returned by `schema/get' or `schema/refresh'."
  (let ((schema-ht (make-hash-table :test #'equal))
        (all-tables (make-hash-table :test #'equal))
        (schema-names nil)
        (all-objects nil))
    (sequ-el-capf--iter-object
     schemas
     (lambda (schema-name schema-val)
       (let ((tables-ht (make-hash-table :test #'equal))
             (views-ht (make-hash-table :test #'equal))
             (objects-ht (make-hash-table :test #'equal))
             (functions nil))
         (push schema-name schema-names)
         (dolist (spec `((table . ,(plist-get schema-val :tables))
                         (view . ,(plist-get schema-val :views))))
           (let ((obj-type (car spec))
                 (mapping (cdr spec)))
             (sequ-el-capf--iter-object
              mapping
              (lambda (obj-name raw-cols)
                (let* ((cols (mapcar #'sequ-el-capf--normalize-column
                                     (sequ-el-capf--seq-to-list raw-cols)))
                       (obj-entry (list :name obj-name
                                        :schema schema-name
                                        :type obj-type
                                        :columns cols))
                       (key (downcase obj-name)))
                  (puthash key obj-entry objects-ht)
                  (if (eq obj-type 'view)
                      (puthash key obj-entry views-ht)
                    (puthash key obj-entry tables-ht))
                  (puthash key (cons obj-entry (gethash key all-tables)) all-tables)
                  (push obj-entry all-objects))))))
         (dolist (fn-raw (sequ-el-capf--seq-to-list (plist-get schema-val :functions)))
           (push (sequ-el-capf--normalize-function fn-raw) functions))
         (puthash (downcase schema-name)
                  (list :name schema-name
                        :tables tables-ht
                        :views views-ht
                        :objects objects-ht
                        :functions (nreverse functions))
                  schema-ht))))
    (let ((entry (list :conn-id conn-id
                       :updated-at updated-at
                       :schemas schema-ht
                       :all-tables all-tables
                       :schema-names (sort schema-names #'string<)
                       :all-objects (nreverse all-objects))))
      (puthash conn-id entry sequ-el-capf--cache)
      (run-hook-with-args 'sequ-el-schema-updated-hook conn-id)
      entry)))

(defun sequ-el-capf-get-cache (conn-id)
  "Return the hydrated in-memory schema cache entry for CONN-ID, or nil."
  (when conn-id
    (gethash conn-id sequ-el-capf--cache)))

(defun sequ-el-capf-clear-cache (&optional conn-id)
  "Clear in-memory schema cache for CONN-ID, or all connections if nil."
  (if conn-id
      (remhash conn-id sequ-el-capf--cache)
    (clrhash sequ-el-capf--cache)))

(defun sequ-el-capf--lookup-object (conn-cache schema-name table-name)
  "Resolve TABLE-NAME (optionally in SCHEMA-NAME) from CONN-CACHE.
Returns an object plist (:name :schema :type :columns) or nil."
  (when (and conn-cache table-name)
    (let ((tkey (downcase table-name)))
      (if schema-name
          (when-let* ((s-entry (gethash (downcase schema-name)
                                        (plist-get conn-cache :schemas))))
            (gethash tkey (plist-get s-entry :objects)))
        (car (gethash tkey (plist-get conn-cache :all-tables)))))))

;;; SQL Statement Tokenizer & Alias/CTE Parser

(defun sequ-el-capf--tokenize (sql)
  "Tokenize SQL into lightweight tokens skipping comments and strings.
Each token is a cons cell (TYPE . VALUE):
  (ident . \"name\")   -- unquoted or double-quoted identifier
  (punct . \".\")      -- punctuation `.`, `,`, `(`, `)`, `*`, `;`"
  (let ((n (length sql))
        (i 0)
        (tokens nil))
    (while (< i n)
      (let ((ch (aref sql i))
            (nxt (and (< (1+ i) n) (aref sql (1+ i)))))
        (cond
         ;; Whitespace
         ((memq ch '(?\s ?\t ?\n ?\r ?\f))
          (setq i (1+ i)))
         ;; Line comment
         ((and (eq ch ?-) (eq nxt ?-))
          (setq i (+ i 2))
          (while (and (< i n) (not (eq (aref sql i) ?\n)))
            (setq i (1+ i))))
         ;; Block comment (nested)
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
         ;; Single-quoted string literal
         ((eq ch ?')
          (setq i (1+ i))
          (let ((done nil))
            (while (and (< i n) (not done))
              (if (eq (aref sql i) ?')
                  (if (and (< (1+ i) n) (eq (aref sql (1+ i)) ?'))
                      (setq i (+ i 2))
                    (setq i (1+ i) done t))
                (setq i (1+ i)))))
          (push '(lit . "'") tokens))
         ;; Double-quoted identifier
         ((eq ch ?\")
          (let ((start (1+ i))
                (done nil)
                (end i))
            (setq i (1+ i))
            (while (and (< i n) (not done))
              (if (eq (aref sql i) ?\")
                  (if (and (< (1+ i) n) (eq (aref sql (1+ i)) ?\"))
                      (setq i (+ i 2))
                    (setq end i i (1+ i) done t))
                (setq i (1+ i))))
            (push (cons 'ident (string-replace "\"\"" "\"" (substring sql start end)))
                  tokens)))
         ;; Dollar-quoted string
         ((and (eq ch ?$)
               (let ((sub (substring sql i)))
                 (string-match "\\`\\$\\(?:[A-Za-z_][A-Za-z0-9_]*\\)?\\$" sub)))
          (let* ((sub (substring sql i))
                 (tag (progn
                        (string-match "\\`\\$\\(?:[A-Za-z_][A-Za-z0-9_]*\\)?\\$" sub)
                        (match-string 0 sub)))
                 (close (string-search tag sql (+ i (length tag)))))
            (setq i (if close (+ close (length tag)) n))
            (push '(lit . "$$") tokens)))
         ;; Punctuation
         ((memq ch '(?. ?, ?\( ?\) ?* ?\;))
          (push (cons 'punct (char-to-string ch)) tokens)
          (setq i (1+ i)))
         ;; Identifier / keyword
         ((or (and (>= ch ?A) (<= ch ?Z))
              (and (>= ch ?a) (<= ch ?z))
              (eq ch ?_))
          (let ((start i))
            (setq i (1+ i))
            (while (and (< i n)
                        (let ((c (aref sql i)))
                          (or (and (>= c ?A) (<= c ?Z))
                              (and (>= c ?a) (<= c ?z))
                              (and (>= c ?0) (<= c ?9))
                              (eq c ?_))))
              (setq i (1+ i)))
            (push (cons 'ident (substring sql start i)) tokens)))
         ;; Operators / numbers
         (t
          (setq i (1+ i))))))
    (vconcat (nreverse tokens))))

(defun sequ-el-capf--ident-p (tok)
  "Return non-nil if TOK is an identifier token."
  (and tok (eq (car tok) 'ident)))

(defun sequ-el-capf--kw-p (tok kw)
  "Return non-nil if TOK is an identifier matching uppercase KW."
  (and tok (eq (car tok) 'ident) (string= (upcase (cdr tok)) kw)))

(defun sequ-el-capf--punct-p (tok ch-str)
  "Return non-nil if TOK is punctuation matching CH-STR."
  (and tok (eq (car tok) 'punct) (string= (cdr tok) ch-str)))

(defun sequ-el-capf--alias-ident-p (tok)
  "Return non-nil if TOK can serve as an implicit alias (not a SQL stop keyword)."
  (and (sequ-el-capf--ident-p tok)
       (not (gethash (upcase (cdr tok)) sequ-el-capf--stop-keywords))))

(defun sequ-el-capf--matching-paren (tokens open-idx)
  "Return index of matching `)' for `(' at OPEN-IDX in TOKENS, or length."
  (let ((len (length tokens))
        (i (1+ open-idx))
        (depth 1))
    (while (and (< i len) (> depth 0))
      (let ((tok (aref tokens i)))
        (cond
         ((sequ-el-capf--punct-p tok "(") (setq depth (1+ depth)))
         ((sequ-el-capf--punct-p tok ")") (setq depth (1- depth)))))
      (setq i (1+ i)))
    (1- i)))

(defun sequ-el-capf--slice-tokens (tokens start end)
  "Return sub-vector of TOKENS from START (inclusive) to END (exclusive)."
  (if (>= start end)
      []
    (cl-subseq tokens start end)))

(defun sequ-el-capf--infer-select-columns (body-tokens conn-cache prior-ctes)
  "Infer column plists from a SELECT query's BODY-TOKENS.
Uses CONN-CACHE and PRIOR-CTES to propagate data types when possible."
  (let* ((len (length body-tokens))
         (ctx (sequ-el-capf--extract-from-joins body-tokens conn-cache prior-ctes))
         (aliases (plist-get ctx :aliases))
         (refs (plist-get ctx :refs))
         (i 0))
    ;; Find opening SELECT
    (while (and (< i len) (not (sequ-el-capf--kw-p (aref body-tokens i) "SELECT")))
      (setq i (1+ i)))
    (if (>= i len)
        nil
      (setq i (1+ i))
      ;; Skip DISTINCT / ALL
      (when (and (< i len)
                 (or (sequ-el-capf--kw-p (aref body-tokens i) "DISTINCT")
                     (sequ-el-capf--kw-p (aref body-tokens i) "ALL")))
        (setq i (1+ i)))
      ;; Split projection expressions until top-level FROM / ; / end
      (let ((depth 0)
            (exprs nil)
            (cur nil)
            (done nil))
        (while (and (< i len) (not done))
          (let ((tok (aref body-tokens i)))
            (cond
             ((sequ-el-capf--punct-p tok "(")
              (setq depth (1+ depth))
              (push tok cur))
             ((sequ-el-capf--punct-p tok ")")
              (setq depth (max 0 (1- depth)))
              (push tok cur))
             ((and (= depth 0)
                   (or (sequ-el-capf--kw-p tok "FROM")
                       (sequ-el-capf--kw-p tok "WHERE")
                       (sequ-el-capf--kw-p tok "UNION")
                       (sequ-el-capf--punct-p tok ";")))
              (setq done t))
             ((and (= depth 0) (sequ-el-capf--punct-p tok ","))
              (when cur (push (nreverse cur) exprs))
              (setq cur nil))
             (t
              (push tok cur))))
          (setq i (1+ i)))
        (when cur (push (nreverse cur) exprs))
        (let ((cols nil))
          (dolist (expr (nreverse exprs))
            (let ((elen (length expr))
                  (last-tok (car (last expr))))
              (cond
               ;; SELECT * -> expand all referenced tables/CTEs
               ((and (= elen 1) (sequ-el-capf--punct-p last-tok "*"))
                (dolist (ref refs)
                  (dolist (c (sequ-el-capf--resolve-ref-columns ref conn-cache prior-ctes))
                    (push c cols))))
               ;; SELECT alias.* -> expand aliased table/CTE
               ((and (= elen 3)
                     (sequ-el-capf--ident-p (nth 0 expr))
                     (sequ-el-capf--punct-p (nth 1 expr) ".")
                     (sequ-el-capf--punct-p (nth 2 expr) "*"))
                (when-let* ((ref (gethash (downcase (cdr (nth 0 expr))) aliases)))
                  (dolist (c (sequ-el-capf--resolve-ref-columns ref conn-cache prior-ctes))
                    (push c cols))))
               ;; expr AS alias
               ((and (>= elen 3)
                     (sequ-el-capf--kw-p (nth (- elen 2) expr) "AS")
                     (sequ-el-capf--ident-p last-tok))
                (let* ((col-name (cdr last-tok))
                       (base-expr (cl-subseq expr 0 (- elen 2)))
                       (inferred (sequ-el-capf--lookup-expr-col
                                  base-expr aliases refs conn-cache prior-ctes)))
                  (push (list :name col-name
                              :raw-type (or (plist-get inferred :raw-type) "cte")
                              :kind (or (plist-get inferred :kind) "unknown")
                              :nullable t)
                        cols)))
               ;; alias.col
               ((and (= elen 3)
                     (sequ-el-capf--ident-p (nth 0 expr))
                     (sequ-el-capf--punct-p (nth 1 expr) ".")
                     (sequ-el-capf--ident-p (nth 2 expr)))
                (let* ((col-name (cdr (nth 2 expr)))
                       (inferred (sequ-el-capf--lookup-expr-col
                                  expr aliases refs conn-cache prior-ctes)))
                  (push (list :name col-name
                              :raw-type (or (plist-get inferred :raw-type) "cte")
                              :kind (or (plist-get inferred :kind) "unknown")
                              :nullable t)
                        cols)))
               ;; Single column identifier
               ((and (= elen 1) (sequ-el-capf--ident-p last-tok))
                (let* ((col-name (cdr last-tok))
                       (inferred (sequ-el-capf--lookup-expr-col
                                  expr aliases refs conn-cache prior-ctes)))
                  (push (list :name col-name
                              :raw-type (or (plist-get inferred :raw-type) "cte")
                              :kind (or (plist-get inferred :kind) "unknown")
                              :nullable t)
                        cols)))
               ;; Complex expression with trailing implicit alias: COUNT(*) cnt
               ((and (>= elen 2) (sequ-el-capf--alias-ident-p last-tok))
                (push (list :name (cdr last-tok)
                            :raw-type "cte"
                            :kind "unknown"
                            :nullable t)
                      cols)))))
          (nreverse cols))))))

(defun sequ-el-capf--lookup-expr-col (expr aliases refs conn-cache ctes)
  "Look up column metadata for simple EXPR (`col' or `alias.col'), or nil."
  (let ((elen (length expr)))
    (cond
     ((and (= elen 3)
           (sequ-el-capf--ident-p (nth 0 expr))
           (sequ-el-capf--punct-p (nth 1 expr) ".")
           (sequ-el-capf--ident-p (nth 2 expr)))
      (let* ((qual (downcase (cdr (nth 0 expr))))
             (cname (downcase (cdr (nth 2 expr))))
             (ref (or (gethash qual aliases)
                      (list :schema nil :table (cdr (nth 0 expr))))))
        (cl-find cname (sequ-el-capf--resolve-ref-columns ref conn-cache ctes)
                 :key (lambda (c) (downcase (plist-get c :name)))
                 :test #'string=)))
     ((and (= elen 1) (sequ-el-capf--ident-p (car expr)))
      (let ((cname (downcase (cdr (car expr))))
            (found nil))
        (dolist (ref refs)
          (unless found
            (setq found (cl-find cname
                                 (sequ-el-capf--resolve-ref-columns ref conn-cache ctes)
                                 :key (lambda (c) (downcase (plist-get c :name)))
                                 :test #'string=))))
        found))
     (t nil))))

(defun sequ-el-capf--resolve-ref-columns (ref conn-cache ctes)
  "Resolve column plist list for table/CTE reference REF."
  (cond
   ((plist-get ref :inline-columns)
    (plist-get ref :inline-columns))
   ((and (null (plist-get ref :schema))
         ctes
         (gethash (downcase (or (plist-get ref :table) "")) ctes))
    (plist-get (gethash (downcase (plist-get ref :table)) ctes) :columns))
   (t
    (when-let* ((obj (sequ-el-capf--lookup-object
                      conn-cache
                      (plist-get ref :schema)
                      (plist-get ref :table))))
      (plist-get obj :columns)))))

(defun sequ-el-capf--parse-ctes (tokens conn-cache)
  "Parse leading `WITH [RECURSIVE] cte [(cols)] AS (...)' definitions in TOKENS.
Returns (CTES-HASH-TABLE . BODY-START-INDEX)."
  (let ((ctes (make-hash-table :test #'equal))
        (len (length tokens))
        (i 0))
    (when (and (> len 0) (sequ-el-capf--kw-p (aref tokens 0) "WITH"))
      (setq i 1)
      (when (and (< i len) (sequ-el-capf--kw-p (aref tokens i) "RECURSIVE"))
        (setq i (1+ i)))
      (let ((more t))
        (while (and more (< i len) (sequ-el-capf--ident-p (aref tokens i)))
          (let ((cte-name (cdr (aref tokens i)))
                (explicit-cols nil))
            (setq i (1+ i))
            ;; Optional explicit column list: cte(col1, col2)
            (when (and (< i len) (sequ-el-capf--punct-p (aref tokens i) "("))
              (let ((close (sequ-el-capf--matching-paren tokens i))
                    (j (1+ i)))
                (while (< j close)
                  (when (sequ-el-capf--ident-p (aref tokens j))
                    (push (list :name (cdr (aref tokens j))
                                :raw-type "cte"
                                :kind "unknown"
                                :nullable t)
                          explicit-cols))
                  (setq j (1+ j)))
                (setq explicit-cols (nreverse explicit-cols)
                      i (1+ close))))
            ;; Expect AS ( ... )
            (if (and (< i len) (sequ-el-capf--kw-p (aref tokens i) "AS"))
                (progn
                  (setq i (1+ i))
                  ;; Skip optional Postgres MATERIALIZED / NOT MATERIALIZED
                  (when (and (< i len) (sequ-el-capf--kw-p (aref tokens i) "NOT"))
                    (setq i (1+ i)))
                  (when (and (< i len) (sequ-el-capf--kw-p (aref tokens i) "MATERIALIZED"))
                    (setq i (1+ i)))
                  (if (and (< i len) (sequ-el-capf--punct-p (aref tokens i) "("))
                      (let* ((close (sequ-el-capf--matching-paren tokens i))
                             (body (sequ-el-capf--slice-tokens tokens (1+ i) close))
                             (cols (or explicit-cols
                                       (sequ-el-capf--infer-select-columns
                                        body conn-cache ctes))))
                        (puthash (downcase cte-name)
                                 (list :name cte-name
                                       :type 'cte
                                       :columns cols)
                                 ctes)
                        (setq i (1+ close))
                        (if (and (< i len) (sequ-el-capf--punct-p (aref tokens i) ","))
                            (setq i (1+ i))
                          (setq more nil)))
                    (setq more nil)))
              (setq more nil))))))
    (cons ctes i)))

(defun sequ-el-capf--extract-from-joins (tokens conn-cache ctes &optional start-idx)
  "Scan TOKENS from START-IDX for `FROM'/'JOIN' table refs and aliases.
Returns plist (:aliases HT :refs LIST)."
  (let ((aliases (make-hash-table :test #'equal))
        (refs nil)
        (len (length tokens))
        (i (or start-idx 0)))
    (while (< i len)
      (let ((tok (aref tokens i)))
        (if (or (sequ-el-capf--kw-p tok "FROM")
                (sequ-el-capf--kw-p tok "JOIN"))
            (let ((is-from (sequ-el-capf--kw-p tok "FROM"))
                  (keep-reading t))
              (setq i (1+ i))
              (while (and keep-reading (< i len))
                ;; Skip LATERAL keyword if present
                (when (sequ-el-capf--kw-p (aref tokens i) "LATERAL")
                  (setq i (1+ i)))
                (cond
                 ;; Subquery: FROM (SELECT ...) [AS] alias
                 ((and (< i len) (sequ-el-capf--punct-p (aref tokens i) "("))
                  (let* ((close (sequ-el-capf--matching-paren tokens i))
                         (sub-toks (sequ-el-capf--slice-tokens tokens (1+ i) close))
                         (sub-cols (sequ-el-capf--infer-select-columns
                                    sub-toks conn-cache ctes))
                         (ref (list :schema nil :table nil :inline-columns sub-cols)))
                    (setq i (1+ close))
                    (when (and (< i len) (sequ-el-capf--kw-p (aref tokens i) "AS"))
                      (setq i (1+ i)))
                    (when (and (< i len) (sequ-el-capf--alias-ident-p (aref tokens i)))
                      (let ((al (cdr (aref tokens i))))
                        (puthash (downcase al) ref aliases)
                        (push ref refs)
                        (setq i (1+ i))))))
                 ;; Table or CTE: [schema.]table [[AS] alias]
                 ((and (< i len) (sequ-el-capf--ident-p (aref tokens i)))
                  (let ((first-name (cdr (aref tokens i)))
                        (schema nil)
                        (table nil))
                    (setq i (1+ i))
                    (if (and (< (1+ i) len)
                             (sequ-el-capf--punct-p (aref tokens i) ".")
                             (sequ-el-capf--ident-p (aref tokens (1+ i))))
                        (setq schema first-name
                              table (cdr (aref tokens (1+ i)))
                              i (+ i 2))
                      (setq table first-name))
                    (let ((ref (list :schema schema :table table)))
                      (push ref refs)
                      ;; Table name itself can be used as qualifier
                      (puthash (downcase table) ref aliases)
                      ;; Optional [AS] alias
                      (cond
                       ((and (< (1+ i) len)
                             (sequ-el-capf--kw-p (aref tokens i) "AS")
                             (sequ-el-capf--ident-p (aref tokens (1+ i))))
                        (puthash (downcase (cdr (aref tokens (1+ i)))) ref aliases)
                        (setq i (+ i 2)))
                       ((and (< i len)
                             (sequ-el-capf--alias-ident-p (aref tokens i)))
                        (puthash (downcase (cdr (aref tokens i))) ref aliases)
                        (setq i (1+ i)))))))
                 (t
                  (setq keep-reading nil)))
                ;; Continue comma-separated FROM items: FROM a u, b o
                (if (and is-from
                         (< i len)
                         (sequ-el-capf--punct-p (aref tokens i) ","))
                    (setq i (1+ i))
                  (setq keep-reading nil))))
          (setq i (1+ i)))))
    (list :aliases aliases :refs (nreverse refs))))

(defun sequ-el-capf-parse-statement-context (sql &optional conn-cache)
  "Parse SQL for CTE definitions, table references, and aliases.
Returns plist (:ctes HT :aliases HT :refs LIST)."
  (let* ((tokens (sequ-el-capf--tokenize (or sql "")))
         (cte-res (sequ-el-capf--parse-ctes tokens conn-cache))
         (ctes (car cte-res))
         (body-start (cdr cte-res))
         (from-res (sequ-el-capf--extract-from-joins tokens conn-cache ctes body-start)))
    (list :ctes ctes
          :aliases (plist-get from-res :aliases)
          :refs (plist-get from-res :refs))))

;;; Candidate Builders & Corfu Annotations

(defun sequ-el-capf--make-candidate (name annotation kind)
  "Create a propertized completion candidate string for Corfu."
  (propertize (copy-sequence name)
              'sequ-el-annotation annotation
              'sequ-el-kind kind))

(defun sequ-el-capf--annotate (candidate)
  "Return Corfu annotation string for CANDIDATE."
  (or (get-text-property 0 'sequ-el-annotation candidate) ""))

(defun sequ-el-capf--kind (candidate)
  "Return `:company-kind' symbol for CANDIDATE."
  (or (get-text-property 0 'sequ-el-kind candidate) 'text))

(defun sequ-el-capf--column-candidates (cols)
  "Build annotated completion candidates from column plist list COLS."
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (col cols)
      (let ((name (plist-get col :name)))
        (when (and name (not (gethash (downcase name) seen)))
          (puthash (downcase name) t seen)
          (let* ((rtype (or (plist-get col :raw-type) ""))
                 (nullable (plist-get col :nullable))
                 (ann (format " %s%s" rtype (if nullable "" " [NOT NULL]"))))
            (push (sequ-el-capf--make-candidate name ann 'field) out)))))
    (nreverse out)))

(defun sequ-el-capf--schema-member-candidates (schema-entry)
  "Build annotated candidates for tables, views, and functions in SCHEMA-ENTRY."
  (let ((out nil))
    (maphash
     (lambda (_k obj)
       (let* ((name (plist-get obj :name))
              (otype (plist-get obj :type))
              (ann (if (eq otype 'view) " view" " table"))
              (kind (if (eq otype 'view) 'interface 'class)))
         (push (sequ-el-capf--make-candidate name ann kind) out)))
     (plist-get schema-entry :objects))
    (dolist (fn (plist-get schema-entry :functions))
      (let ((name (plist-get fn :name))
            (ret (plist-get fn :return-type)))
        (push (sequ-el-capf--make-candidate
               name
               (if (string-empty-p ret) " fn" (format " fn -> %s" ret))
               'function)
              out)))
    (sort out (lambda (a b) (string< a b)))))

(defun sequ-el-capf--preceded-by-table-clause-p (start)
  "Return non-nil if START is immediately preceded by FROM or JOIN."
  (save-excursion
    (goto-char start)
    (skip-chars-backward " \t\n\r")
    (let ((end (point)))
      (skip-chars-backward "A-Za-z_")
      (let ((word (upcase (buffer-substring-no-properties (point) end))))
        (member word '("FROM" "JOIN"))))))

(defun sequ-el-capf--in-string-or-comment-p ()
  "Return non-nil if point is inside a string literal or comment."
  (let ((ppss (syntax-ppss)))
    (or (nth 3 ppss) (nth 4 ppss))))

;;; Main CAPF Entry Point

;;;###autoload
(defun sequ-el-capf ()
  "Zero-IPC `completion-at-point-functions' backend for `sequ-el-mode'.
Completes `schema.' -> tables/views, `schema.table.' -> columns,
`alias.' / `cte.' -> columns, and bare identifiers from the in-memory
schema cache without issuing any RPC or database calls."
  (when (and (boundp 'sequ-el-current-connection)
             sequ-el-current-connection
             (not (sequ-el-capf--in-string-or-comment-p)))
    (when-let* ((conn-cache (sequ-el-capf-get-cache sequ-el-current-connection)))
      (let* ((end (point))
             (chain-start (save-excursion
                            (skip-chars-backward "A-Za-z0-9_.")
                            (point)))
             (chain (buffer-substring-no-properties chain-start end))
             (parts (split-string chain "\\."))
             (nparts (length parts))
             (prefix (car (last parts)))
             (prefix-start (- end (length prefix)))
             (in-table-clause (sequ-el-capf--preceded-by-table-clause-p chain-start))
             (stmt (or (and (fboundp 'sequ-el-statement-at-point)
                            (sequ-el-statement-at-point))
                       (buffer-substring-no-properties (point-min) (point-max))))
             (candidates nil))
        (cond
         ;; Case 1: schema.table.<col>
         ((= nparts 3)
          (let ((schema-name (nth 0 parts))
                (table-name (nth 1 parts)))
            (when-let* ((obj (sequ-el-capf--lookup-object conn-cache schema-name table-name)))
              (setq candidates (sequ-el-capf--column-candidates
                                (plist-get obj :columns))))))

         ;; Case 2: qualifier.<member> (alias., cte., schema., or table.)
         ((= nparts 2)
          (let* ((qual (nth 0 parts))
                 (qkey (downcase qual))
                 (schema-entry (gethash qkey (plist-get conn-cache :schemas))))
            (if (and in-table-clause schema-entry)
                (setq candidates (sequ-el-capf--schema-member-candidates schema-entry))
              (let* ((ctx (sequ-el-capf-parse-statement-context stmt conn-cache))
                     (aliases (plist-get ctx :aliases))
                     (ctes (plist-get ctx :ctes))
                     (alias-ref (gethash qkey aliases))
                     (cte-entry (gethash qkey ctes)))
                (cond
                 (alias-ref
                  (setq candidates (sequ-el-capf--column-candidates
                                    (sequ-el-capf--resolve-ref-columns
                                     alias-ref conn-cache ctes))))
                 (cte-entry
                  (setq candidates (sequ-el-capf--column-candidates
                                    (plist-get cte-entry :columns))))
                 (schema-entry
                  (setq candidates (sequ-el-capf--schema-member-candidates schema-entry)))
                 (t
                  (when-let* ((obj (sequ-el-capf--lookup-object conn-cache nil qual)))
                    (setq candidates (sequ-el-capf--column-candidates
                                      (plist-get obj :columns))))))))))

         ;; Case 3: bare identifier (prefix non-empty or right after FROM/JOIN)
         ((and (= nparts 1) (or (not (string-empty-p prefix)) in-table-clause))
          (let* ((ctx (sequ-el-capf-parse-statement-context stmt conn-cache))
                 (ctes (plist-get ctx :ctes))
                 (refs (plist-get ctx :refs))
                 (out nil)
                 (seen (make-hash-table :test #'equal)))
            (cl-flet ((add-cand (name ann kind)
                        (let ((k (concat (downcase name) "|" (symbol-name kind))))
                          (unless (gethash k seen)
                            (puthash k t seen)
                            (push (sequ-el-capf--make-candidate name ann kind) out)))))
              ;; In SELECT/WHERE/ON: prioritize in-scope columns first
              (unless in-table-clause
                (dolist (ref refs)
                  (dolist (col (sequ-el-capf--resolve-ref-columns ref conn-cache ctes))
                    (let* ((cname (plist-get col :name))
                           (rtype (or (plist-get col :raw-type) ""))
                           (nullable (plist-get col :nullable)))
                      (add-cand cname
                                (format " %s%s" rtype (if nullable "" " [NOT NULL]"))
                                'field)))))
              ;; CTE names
              (maphash (lambda (_k cte)
                         (add-cand (plist-get cte :name) " cte" 'struct))
                       ctes)
              ;; Schema names
              (dolist (sname (plist-get conn-cache :schema-names))
                (add-cand sname " schema" 'module))
              ;; Tables & views
              (dolist (obj (plist-get conn-cache :all-objects))
                (let ((oname (plist-get obj :name))
                      (sname (plist-get obj :schema))
                      (otype (plist-get obj :type)))
                  (add-cand oname
                            (format " %s (%s)"
                                    (if (eq otype 'view) "view" "table")
                                    sname)
                            (if (eq otype 'view) 'interface 'class)))))
            (setq candidates (nreverse out)))))

        (when candidates
          (list prefix-start end candidates
                :exclusive 'no
                :annotation-function #'sequ-el-capf--annotate
                :company-kind #'sequ-el-capf--kind))))))

(provide 'sequ-el-capf)
;;; sequ-el-capf.el ends here
