;;; sequ-el-tests.el --- ERT test suite for sequ-el -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit and integration tests for `sequ-el.el' and `sequ-el-rpc.el'.

;;; Code:

(require 'ert)
(require 'hideshow)
(require 'sql)
(require 'sequ-el)
(require 'sequ-el-capf)
(require 'sequ-el-record)
(require 'sequ-el-results)
(require 'sequ-el-rpc)
(require 'sequ-el-status)
(require 'sequ-el-treemacs)

;;; Statement Boundary Detection Tests

(ert-deftest sequ-el-test-statement-multi-basic ()
  "Extract individual statements across a multi-statement buffer."
  (with-temp-buffer
    (insert "SELECT 1;\n\nSELECT 2;\nSELECT 3")
    ;; Start of first statement
    (goto-char (point-min))
    (should (equal (sequ-el-statement-at-point) "SELECT 1"))
    ;; Right before first semicolon
    (search-forward ";")
    (backward-char 1)
    (should (equal (sequ-el-statement-at-point) "SELECT 1"))
    ;; Right after first semicolon (still on line 1)
    (forward-char 1)
    (should (equal (sequ-el-statement-at-point) "SELECT 1"))
    ;; Blank line before second statement -> selects second statement
    (forward-char 1)
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))
    ;; Inside second statement
    (search-forward "SELECT 2")
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))
    ;; Final statement without trailing semicolon
    (goto-char (point-max))
    (should (equal (sequ-el-statement-at-point) "SELECT 3"))))

(ert-deftest sequ-el-test-statement-same-line ()
  "Handle multiple statements separated by semicolons on the same line."
  (with-temp-buffer
    (insert "SELECT 1; SELECT 2;")
    ;; Right after first semicolon
    (goto-char 10)
    (should (equal (sequ-el-statement-at-point) "SELECT 1"))
    ;; At start of second statement
    (goto-char 11)
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))
    ;; After second semicolon at end of line
    (goto-char (point-max))
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))))

(ert-deftest sequ-el-test-statement-single-and-double-quotes ()
  "Ignore semicolons inside single-quoted strings and double-quoted identifiers."
  (with-temp-buffer
    (insert "SELECT 'a;b', 'it''s; still string', \"col;1\", \"x\"\"y;z\" FROM t;\nSELECT 2;")
    (goto-char 15)
    (should (equal (sequ-el-statement-at-point)
                   "SELECT 'a;b', 'it''s; still string', \"col;1\", \"x\"\"y;z\" FROM t"))
    (goto-char (point-max))
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))))

(ert-deftest sequ-el-test-statement-comments ()
  "Ignore semicolons inside `--' line comments and nested `/* */' block comments."
  (with-temp-buffer
    (insert (concat
             "SELECT 1 -- ; 'unclosed quote in comment\n"
             "  /* outer ; /* nested ; comment */ still comment ; */\n"
             "FROM dual; -- trailing comment on stmt 1\n"
             "-- header comment for stmt 2\n"
             "SELECT 2;\n"
             "-- trailing file comment\n"))
    (goto-char (point-min))
    (should (equal (sequ-el-statement-at-point)
                   (concat "SELECT 1 -- ; 'unclosed quote in comment\n"
                           "  /* outer ; /* nested ; comment */ still comment ; */\n"
                           "FROM dual")))
    ;; On trailing inline comment after stmt 1's semicolon
    (search-forward "trailing comment")
    (should (equal (sequ-el-statement-at-point)
                   (concat "SELECT 1 -- ; 'unclosed quote in comment\n"
                           "  /* outer ; /* nested ; comment */ still comment ; */\n"
                           "FROM dual")))
    ;; Inside statement 2 (must not include stmt 1's trailing inline comment)
    (search-forward "SELECT 2")
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))
    ;; Trailing file comment at EOF resolves to last statement
    (goto-char (point-max))
    (should (equal (sequ-el-statement-at-point) "SELECT 2"))))

(ert-deftest sequ-el-test-statement-dollar-quotes ()
  "Respect Postgres `$$' and `$tag$' dollar-quoted strings without breaking `$1'."
  (with-temp-buffer
    (insert (concat
             "CREATE FUNCTION f() RETURNS int AS $$\n"
             "BEGIN\n"
             "  PERFORM 'x;y';\n"
             "  RETURN 1;\n"
             "END;\n"
             "$$ LANGUAGE plpgsql;\n"
             "SELECT $fn$ a;b;c $fn$, $1 FROM params;"))
    (goto-char (point-min))
    (should (equal (sequ-el-statement-at-point)
                   (concat "CREATE FUNCTION f() RETURNS int AS $$\n"
                           "BEGIN\n"
                           "  PERFORM 'x;y';\n"
                           "  RETURN 1;\n"
                           "END;\n"
                           "$$ LANGUAGE plpgsql")))
    (goto-char (point-max))
    (should (equal (sequ-el-statement-at-point)
                   "SELECT $fn$ a;b;c $fn$, $1 FROM params"))))

(ert-deftest sequ-el-test-statement-empty-or-comments-only ()
  "Return nil when buffer has only whitespace or comments."
  (with-temp-buffer
    (insert "   \n-- only a comment\n/* block comment */\n;")
    (goto-char (point-min))
    (should (null (sequ-el-statement-bounds-at-point)))
    (should (null (sequ-el-statement-at-point)))))

;;; Connection Configuration & Lazy Secret Resolution Tests

(ert-deftest sequ-el-test-lazy-secret-resolution-and-payload ()
  "Secrets are resolved lazily at connect time without mutating `sequ-el-connections'."
  (let* ((calls 0)
         (secret-fn (lambda ()
                      (setq calls (1+ calls))
                      "super-secret-value"))
         (sequ-el-connections
          `(("prod"
             :dialect postgres
             :params (:host "db.internal" :port 5432)
             :auth (:type "password" :user "analyst" :password ,secret-fn)
             :schemas ("public" "analytics")
             :read-only t)
            ("mem"
             :dialect "sqlite"))))
    ;; Defining config must NOT invoke the secret lambda
    (should (= calls 0))
    (let* ((payload (sequ-el--build-connect-payload "prod"))
           (encoded (jsonrpc--json-encode payload)))
      (should (= calls 1))
      (should (equal (plist-get payload :conn_id) "prod"))
      (should (equal (plist-get payload :dialect) "postgres"))
      (should (equal (plist-get (plist-get payload :auth) :password) "super-secret-value"))
      (should (equal (plist-get payload :schemas) ["public" "analytics"]))
      (should (eq (plist-get payload :read_only) t))
      ;; Original connection spec must still hold the lambda, never the resolved secret
      (should (functionp (plist-get (plist-get (cdr (assoc "prod" sequ-el-connections)) :auth)
                                    :password)))
      (should (string-match-p "\"read_only\":true" encoded))
      (should (string-match-p "\"schemas\":\\[\"public\",\"analytics\"\\]" encoded)))

    ;; Minimal sqlite config defaults auth to none, params to {}, schemas to null, read_only false
    (let* ((mem-payload (sequ-el--build-connect-payload "mem"))
           (mem-encoded (jsonrpc--json-encode mem-payload)))
      (should (eq (plist-get mem-payload :read_only) :json-false))
      (should (null (plist-get mem-payload :schemas)))
      (should (string-match-p "\"params\":{}" mem-encoded))
      (should (string-match-p "\"read_only\":false" mem-encoded))
      (should (string-match-p "\"schemas\":null" mem-encoded)))))

(ert-deftest sequ-el-test-unknown-connection-errors ()
  "Unknown connection IDs raise a `user-error'."
  (let ((sequ-el-connections nil))
    (should-error (sequ-el--build-connect-payload "missing") :type 'user-error)))

;;; Minor Mode Non-Interference & Keybindings Tests

(ert-deftest sequ-el-test-minor-mode-preserves-sql-mode ()
  "Enabling `sequ-el-mode' inside `sql-mode' preserves major mode, font-lock, and folding."
  (with-temp-buffer
    (sql-mode)
    (should (eq major-mode 'sql-mode))
    (should sequ-el-mode)
    (let ((fl-defaults font-lock-defaults))
      (hs-minor-mode 1)
      (should hs-minor-mode)
      (sequ-el-mode -1)
      (sequ-el-mode 1)
      (should (eq major-mode 'sql-mode))
      (should (equal font-lock-defaults fl-defaults))
      (should hs-minor-mode))))

(ert-deftest sequ-el-test-localleader-bindings ()
  "Localleader map defines Doom bindings c, e, r, b, and k."
  (should (eq (lookup-key sequ-el-localleader-map (kbd "c")) #'sequ-el-connect))
  (should (eq (lookup-key sequ-el-localleader-map (kbd "e")) #'sequ-el-execute-at-point))
  (should (eq (lookup-key sequ-el-localleader-map (kbd "r")) #'sequ-el-execute-region))
  (should (eq (lookup-key sequ-el-localleader-map (kbd "b")) #'sequ-el-execute-buffer))
  (should (eq (lookup-key sequ-el-localleader-map (kbd "k")) #'sequ-el-cancel-task)))

;;; Live Elisp <-> Python JSON-RPC Round-Trip Test

(ert-deftest sequ-el-test-live-rpc-sqlite-roundtrip ()
  "Launch `sequ_el_server' via `sequ-el-rpc' and execute a live SQLite query."
  (let* ((sequ-el-connections
          '(("ert-mem" :dialect "sqlite" :params (:database ":memory:"))))
         (received-result nil)
         (received-meta nil)
         (progress-events nil)
         (sequ-el-results-display-function
          (lambda (res meta)
            (setq received-result res
                  received-meta meta)))
         (sequ-el-rpc-progress-hook
          (list (lambda (params) (push params progress-events)))))
    (unwind-protect
        (progn
          ;; Synchronous connect check
          (let ((conn-res (sequ-el-rpc-request-sync
                           'connection/connect
                           (sequ-el--build-connect-payload "ert-mem"))))
            (should (equal (plist-get conn-res :conn_id) "ert-mem"))
            (should (string-prefix-p "SQLite " (plist-get conn-res :server_version))))

          ;; Execute statement at point asynchronously and wait for callback
          (with-temp-buffer
            (sql-mode)
            (setq sequ-el-current-connection "ert-mem")
            (insert "SELECT 1 AS a;\nSELECT 40 + 2 AS answer, 'hello;world' AS greeting;")
            (goto-char (point-max))
            (sequ-el-execute-at-point)
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (null received-result) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should received-result)
            (should (equal (plist-get received-meta :conn-id) "ert-mem"))
            (should (equal (plist-get received-result :row_count) 1))
            (should (equal (plist-get received-result :rows) [[42 "hello;world"]]))
            (should (eq (plist-get received-result :has_more) :json-false))
            (should (> (length progress-events) 0))))
      (sequ-el-rpc-stop-server))))

;;; Results Grid Rendering, Text Properties, History Ring & Performance Tests

(defun sequ-el-test--make-result (cols rows &optional row-count has-more exec-ms fetch-ms payload-bytes)
  "Helper constructing a JSON-RPC `query/execute' result plist."
  (list :columns cols
        :rows rows
        :truncated_cells []
        :row_count (or row-count (length rows))
        :has_more (if has-more t :json-false)
        :exec_ms (or exec-ms 12)
        :fetch_ms (or fetch-ms 3)
        :payload_bytes (or payload-bytes 256)
        :warnings []))

(ert-deftest sequ-el-test-results-grid-rendering-and-properties ()
  "Grid renders aligned padded cells, per-kind faces, text properties, and header banner."
  (let* ((src-buf (generate-new-buffer " *sequ-el-test-sql*"))
         (cols (vector
                '(:name "id" :raw_type "int8" :kind "int" :nullable :json-false)
                '(:name "label%" :raw_type "text" :kind "string" :nullable t)
                '(:name "flag" :raw_type "bool" :kind "bool" :nullable t)
                '(:name "ts" :raw_type "timestamp" :kind "datetime" :nullable t)
                '(:name "raw" :raw_type "bytea" :kind "binary" :nullable t)))
         (rows (vector
                (vector 7 "alice" t "2026-12-09T14:30:00" "<binary 4 B>")
                (vector 1000 nil :json-false nil nil)))
         (result (sequ-el-test--make-result cols rows 500 t 1840 120 1024))
         (res-buf nil))
    (unwind-protect
        (progn
          (setq res-buf (sequ-el-results-display
                         result
                         (list :conn-id "local" :sql "SELECT * FROM demo" :source-buffer src-buf)
                         t))
          (with-current-buffer res-buf
            (should (derived-mode-p 'sequ-el-results-mode))
            (should buffer-read-only)
            (should truncate-lines)

            ;; Row 0, Col 0: numeric `7' right-aligned to width 4 ("   7")
            (goto-char (point-min))
            (should (equal (buffer-substring-no-properties (point) (+ (point) 4)) "   7"))
            (should (equal (sequ-el-results-cell-at-point) '(0 . 0)))
            (should (eql (sequ-el-results-value-at-point) 7))
            (should (eq (get-text-property (point) 'face) 'sequ-el-results-number-face))

            ;; Row 0, Col 2: bool `true'
            (search-forward "true")
            (backward-char 1)
            (should (equal (sequ-el-results-cell-at-point) '(0 . 2)))
            (should (eq (sequ-el-results-value-at-point) t))
            (should (eq (get-text-property (point) 'face) 'sequ-el-results-bool-face))

            ;; Row 0, Col 3: datetime face
            (search-forward "2026-12-09T14:30:00")
            (backward-char 1)
            (should (equal (sequ-el-results-cell-at-point) '(0 . 3)))
            (should (eq (get-text-property (point) 'face) 'sequ-el-results-date-face))

            ;; Row 0, Col 4: binary face
            (search-forward "<binary 4 B>")
            (backward-char 1)
            (should (equal (sequ-el-results-cell-at-point) '(0 . 4)))
            (should (eq (get-text-property (point) 'face) 'sequ-el-results-binary-face))

            ;; Row 1, Col 1: NULL renders with dim italic null face and raw nil value
            (search-forward "NULL")
            (backward-char 1)
            (should (equal (sequ-el-results-cell-at-point) '(1 . 1)))
            (should (null (sequ-el-results-value-at-point)))
            (should (eq (get-text-property (point) 'face) 'sequ-el-results-null-face))

            ;; Header line contains frozen headers (with escaped %%) and status banner
            (let ((hdr (sequ-el-results--header-line)))
              (should (string-match-p "label%%" hdr))
              (should (string-match-p "2/500\\+ rows" hdr))
              (should (string-match-p "exec: 1\\.84s" hdr))
              (should (string-match-p "fetch: 0\\.12s" hdr)))))
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest sequ-el-test-results-history-ring-navigation ()
  "Rolling 5-query history ring retains the latest 5 queries and steps via [ and ]."
  (let* ((src-a (generate-new-buffer " *sequ-el-hist-a*"))
         (src-b (generate-new-buffer " *sequ-el-hist-b*"))
         (cols (vector '(:name "q" :raw_type "int" :kind "int" :nullable :json-false)))
         (res-a nil)
         (res-b nil))
    (unwind-protect
        (progn
          ;; Push 6 queries into buffer A (ring size 5 -> query 1 drops off)
          (dotimes (i 6)
            (let ((n (1+ i)))
              (setq res-a
                    (sequ-el-results-display
                     (sequ-el-test--make-result cols (vector (vector n)) 1 nil 10 2 64)
                     (list :conn-id "local" :sql (format "SELECT %d" n) :source-buffer src-a)
                     t))))
          ;; Push 1 query into buffer B (must remain independent)
          (setq res-b
                (sequ-el-results-display
                 (sequ-el-test--make-result cols (vector (vector 999)) 1 nil 5 1 64)
                 (list :conn-id "local" :sql "SELECT 999" :source-buffer src-b)
                 t))

          (with-current-buffer res-b
            (should (= (ring-length sequ-el--history-ring) 1))
            (should (eql (sequ-el-results-value-at-point (point-min)) 999)))

          (with-current-buffer res-a
            (should (= (ring-length sequ-el--history-ring) 5))
            ;; Newest is query 6 at index 0
            (should (= sequ-el--history-index 0))
            (should (eql (sequ-el-results-value-at-point (point-min)) 6))
            ;; Step backward through 5 -> 4 -> 3 -> 2
            (sequ-el-results-history-prev)
            (should (= sequ-el--history-index 1))
            (should (eql (sequ-el-results-value-at-point (point-min)) 5))
            (sequ-el-results-history-prev)
            (sequ-el-results-history-prev)
            (sequ-el-results-history-prev)
            (should (= sequ-el--history-index 4))
            (should (eql (sequ-el-results-value-at-point (point-min)) 2))
            ;; Stepping past oldest stays at index 4
            (sequ-el-results-history-prev)
            (should (= sequ-el--history-index 4))
            ;; Step forward back toward newest
            (sequ-el-results-history-next)
            (should (= sequ-el--history-index 3))
            (should (eql (sequ-el-results-value-at-point (point-min)) 3))))
      (dolist (b (list res-a res-b src-a src-b))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest sequ-el-test-results-memory-budget-eviction-and-rerun ()
  "Oversized history payloads evict oldest rows first while preserving SQL; `g' re-runs."
  (let* ((sequ-el-history-max-bytes 1000)
         (sequ-el-connections '(("ert-evict" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-evict-sql*"))
         (cols (vector '(:name "val" :raw_type "int" :kind "int" :nullable :json-false)))
         (res-buf nil))
    (unwind-protect
        (progn
          ;; Connect live SQLite backend so `g' can re-run the evicted slot end-to-end
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-evict"))

          ;; Insert 3 queries of 600 bytes each (budget = 1000 -> older slots evicted)
          (dolist (n '(10 20 30))
            (setq res-buf
                  (sequ-el-results-display
                   (sequ-el-test--make-result cols (vector (vector n)) 1 nil 15 2 600)
                   (list :conn-id "ert-evict"
                         :sql (format "SELECT %d AS val" n)
                         :source-buffer src-buf)
                   t)))

          (with-current-buffer res-buf
            ;; Newest slot (30) stays hydrated; older slots (20, 10) evicted
            (should (null (plist-get (ring-ref sequ-el--history-ring 0) :evicted)))
            (should (eq (plist-get (ring-ref sequ-el--history-ring 1) :evicted) t))
            (should (eq (plist-get (ring-ref sequ-el--history-ring 2) :evicted) t))
            (should (null (plist-get (ring-ref sequ-el--history-ring 1) :rows)))
            (should (equal (plist-get (ring-ref sequ-el--history-ring 1) :sql) "SELECT 20 AS val"))
            (should (<= (sequ-el-results--retained-bytes sequ-el--history-ring)
                        sequ-el-history-max-bytes))

            ;; Navigate to evicted slot 1 (SELECT 20 AS val)
            (sequ-el-results-history-prev)
            (should (string-match-p "Payload evicted — press g to re-run" (buffer-string)))
            (should (string-match-p "SELECT 20 AS val" (buffer-string)))

            ;; Press `g' to re-run and re-hydrate slot 1 in-place
            (sequ-el-results-rerun)
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (plist-get (ring-ref sequ-el--history-ring 1) :evicted)
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (null (plist-get (ring-ref sequ-el--history-ring 1) :evicted)))
            (should (eql (sequ-el-results-value-at-point (point-min)) 20))))
      (sequ-el-rpc-stop-server)
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest sequ-el-test-results-render-500x30-under-20ms ()
  "Rendering a 500x30 typed grid completes in under 20ms."
  (let* ((src-buf (generate-new-buffer " *sequ-el-bench-sql*"))
         (ncols 30)
         (nrows 500)
         (cols (make-vector ncols nil))
         (rows (make-vector nrows nil))
         (res-buf nil))
    (dotimes (c ncols)
      (let ((kind (pcase (mod c 5)
                    (0 "int")
                    (1 "string")
                    (2 "float")
                    (3 "datetime")
                    (_ "bool"))))
        (aset cols c (list :name (format "col_%02d" c)
                           :raw_type kind
                           :kind kind
                           :nullable t))))
    (dotimes (r nrows)
      (let ((row (make-vector ncols nil)))
        (dotimes (c ncols)
          (aset row c
                (if (zerop (mod (+ r c) 17))
                    nil
                  (pcase (mod c 5)
                    (0 (+ (* r 100) c))
                    (1 (format "item_%d_%d" r c))
                    (2 (* (+ r 1) 1.25))
                    (3 "2026-12-09T14:30:00")
                    (_ (if (cl-evenp r) t :json-false))))))
        (aset rows r row)))
    (unwind-protect
        (let* ((result (sequ-el-test--make-result cols rows nrows t 45 12 240000))
               (start (float-time)))
          (setq res-buf (sequ-el-results-display
                         result
                         (list :conn-id "bench" :sql "SELECT * FROM big" :source-buffer src-buf)
                         t))
          (let ((elapsed-ms (* 1000.0 (- (float-time) start))))
            (message "sequ-el 500x30 render time: %.2f ms" elapsed-ms)
            (should (< elapsed-ms 20.0))
            (with-current-buffer res-buf
              (should (= (count-lines (point-min) (point-max)) nrows))
              (should (equal (sequ-el-results-cell-at-point (point-min)) '(0 . 0))))))
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

;;; Ghostel-Style Visual Status Indicator Tests

(ert-deftest sequ-el-test-status-idle-and-global-mode-string ()
  "Status item is installed in `global-mode-string' and silent when idle."
  (unwind-protect
      (progn
        (sequ-el-status-reset)
        (should (member sequ-el-status--mode-line-item global-mode-string))
        (should (equal (sequ-el-status-mode-line-string) ""))
        (should (null sequ-el-status--spinner-timer)))
    (sequ-el-status-reset)))

(ert-deftest sequ-el-test-status-lifecycle-and-badges ()
  "Spinner animates while running, mirrors header-line, auto-clears ✓, persists ✗."
  (let* ((sequ-el-status-success-duration 0.05)
         (src-buf (generate-new-buffer " *sequ-el-status-sql*"))
         (cols (vector '(:name "x" :raw_type "int" :kind "int" :nullable :json-false)))
         (res-buf nil))
    (unwind-protect
        (progn
          (sequ-el-status-reset)
          (setq res-buf (sequ-el-results-display
                         (sequ-el-test--make-result cols (vector (vector 1)))
                         (list :conn-id "local" :sql "SELECT 1" :source-buffer src-buf)
                         t))

          ;; Start task -> spinner timer starts and mirrors into results header-line
          (sequ-el-status-on-task-start
           (list :task-id "st-1" :conn-id "local" :kind "execute" :buffer src-buf))
          (should (timerp sequ-el-status--spinner-timer))
          (let ((s0 (sequ-el-status-mode-line-string)))
            (should (string-match-p "⠋" s0))
            (should (string-match-p "executing" s0)))

          ;; Progress notification updates phase and tick advances braille frame
          (sequ-el-status-on-progress
           (list :task_id "st-1" :conn_id "local" :kind "execute"
                 :phase "fetching" :detail "Fetching rows" :elapsed_ms 150))
          (sequ-el-status--tick)
          (let ((s1 (sequ-el-status-mode-line-string)))
            (should (string-match-p "⠙" s1))
            (should (string-match-p "fetching" s1)))
          (with-current-buffer res-buf
            (should (string-match-p "⠙ fetching" (sequ-el-results--header-line))))

          ;; Success -> spinner stops, shows ✓, then auto-clears after success-duration
          (sequ-el-status-on-task-finish "st-1" 'success (list :row_count 42))
          (should (null sequ-el-status--spinner-timer))
          (should (string-match-p "✓ 42 rows" (sequ-el-status-mode-line-string)))
          (sleep-for 0.12)
          (should (equal (sequ-el-status-mode-line-string) ""))
          (with-current-buffer res-buf
            (should (null sequ-el-results--status-prefix)))

          ;; Failure -> persistent ✗ remains until explicitly cleared
          (sequ-el-status-on-task-start
           (list :task-id "st-2" :conn-id "local" :kind "execute" :buffer src-buf))
          (sequ-el-status-on-task-finish "st-2" 'error (list :code -32001 :message "bad SQL"))
          (should (null sequ-el-status--spinner-timer))
          (should (string-match-p "✗ error" (sequ-el-status-mode-line-string)))
          (sleep-for 0.1)
          (should (string-match-p "✗ error" (sequ-el-status-mode-line-string)))
          (sequ-el-status-clear)
          (should (equal (sequ-el-status-mode-line-string) "")))
      (sequ-el-status-reset)
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest sequ-el-test-status-live-sqlite-spinner-and-cancel ()
  "Long-running SQLite CTE animates spinner without blocking and cancels to ⊘ cancelled."
  (let* ((sequ-el-status-spinner-interval 0.03)
         (sequ-el-status-success-duration 0.15)
         (sequ-el-connections '(("ert-cancel" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-cancel-sql*"))
         (cols (vector '(:name "n" :raw_type "int" :kind "int" :nullable :json-false)))
         (res-buf nil))
    (unwind-protect
        (progn
          (sequ-el-status-reset)
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-cancel"))
          (with-current-buffer src-buf
            (sql-mode)
            (setq sequ-el-current-connection "ert-cancel"))
          ;; Seed a results buffer so active query spinner mirrors in header-line-format
          (setq res-buf (sequ-el-results-display
                         (sequ-el-test--make-result cols (vector (vector 0)))
                         (list :conn-id "ert-cancel" :sql "SELECT 0" :source-buffer src-buf)
                         t))

          (with-current-buffer src-buf
            (insert (concat
                     "WITH RECURSIVE cnt(x) AS ("
                     "  SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 100000000"
                     ") SELECT COUNT(*) FROM cnt;"))
            (goto-char (point-min))
            (sequ-el-execute-at-point)

            ;; Observe spinner animating smoothly across multiple frames without blocking
            (let ((seen-frames nil)
                  (deadline (+ (float-time) 2.0)))
              (while (and (< (length seen-frames) 3) (< (float-time) deadline))
                (sleep-for 0.04)
                (let ((ml (sequ-el-status-mode-line-string)))
                  (when (string-match "[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]" ml)
                    (cl-pushnew (match-string 0 ml) seen-frames :test #'equal))))
              (should (>= (length seen-frames) 3)))
            (with-current-buffer res-buf
              (should (string-match-p "[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]" (sequ-el-results--header-line))))

            ;; Cancel via `sequ-el-cancel-task' (SPC m k)
            (sequ-el-cancel-task)
            (let ((deadline (+ (float-time) 3.0)))
              (while (and (> (length (sequ-el-status-active-tasks)) 0)
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (= (length (sequ-el-status-active-tasks)) 0))
            (should (null sequ-el-status--spinner-timer))
            (should (string-match-p "⊘ cancelled" (sequ-el-status-mode-line-string)))
            (with-current-buffer res-buf
              (should (string-match-p "⊘ cancelled" (sequ-el-results--header-line))))
            ;; Auto-clears cleanly after transient duration
            (sleep-for 0.22)
            (should (equal (sequ-el-status-mode-line-string) ""))))
      (sequ-el-rpc-stop-server)
      (sequ-el-status-reset)
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

;;; M2.1 Sorting, Filtering, Yanking & Vertical Record Viewer Tests

(ert-deftest sequ-el-test-results-sort-types-and-nulls ()
  "Type-aware sorting cycles ASC -> DESC -> original with NULL always last."
  (let* ((src-buf (generate-new-buffer " *sequ-el-sort-sql*"))
         (cols (vector
                '(:name "amt" :raw_type "int8" :kind "int" :nullable t)
                '(:name "dt" :raw_type "date" :kind "date" :nullable t)
                '(:name "flag" :raw_type "bool" :kind "bool" :nullable t)))
         (rows (vector
                (vector 10 "2026-03-01" t)
                (vector nil nil nil)
                (vector 2 "2026-01-15" :json-false)
                (vector 100 "2025-12-31" t)
                (vector -5 "2026-02-01" :json-false)))
         (res-buf nil))
    (unwind-protect
        (progn
          (setq res-buf (sequ-el-results-display
                         (sequ-el-test--make-result cols rows)
                         (list :conn-id "local" :sql "SELECT *" :source-buffer src-buf)
                         t))
          (with-current-buffer res-buf
            ;; Sort col 0 (int): ASC -> -5, 2, 10, 100, NULL
            (goto-char (point-min))
            (sequ-el-results-cycle-sort)
            (should (equal sequ-el--sort-state '(0 . asc)))
            (should (equal (sequ-el-results--visible-column-values 0)
                           '(-5 2 10 100 nil)))
            (let ((hdr (sequ-el-results--header-line)))
              (should (string-match-p "amt ▲" hdr))
              (should (string-match-p "\\[sorted: preview\\]" hdr)))

            ;; Sort col 0 (int): DESC -> 100, 10, 2, -5, NULL (NULL still last!)
            (sequ-el-results-cycle-sort)
            (should (equal sequ-el--sort-state '(0 . desc)))
            (should (equal (sequ-el-results--visible-column-values 0)
                           '(100 10 2 -5 nil)))
            (should (string-match-p "amt ▼" (sequ-el-results--header-line)))

            ;; Third press restores original order
            (sequ-el-results-cycle-sort)
            (should (null sequ-el--sort-state))
            (should (equal (sequ-el-results--visible-column-values 0)
                           '(10 nil 2 100 -5)))

            ;; Sort col 1 (date): chronological ASC with NULL last
            (sequ-el-results--goto-column 1)
            (sequ-el-results-cycle-sort)
            (should (equal (sequ-el-results--visible-column-values 1)
                           '("2025-12-31" "2026-01-15" "2026-02-01" "2026-03-01" nil)))
            ;; DESC date with NULL still last
            (sequ-el-results-cycle-sort)
            (should (equal (sequ-el-results--visible-column-values 1)
                           '("2026-03-01" "2026-02-01" "2026-01-15" "2025-12-31" nil)))))
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest sequ-el-test-results-filter-and-sort ()
  "Live filtering narrows visible rows case-insensitively and composes with sort."
  (let* ((src-buf (generate-new-buffer " *sequ-el-flt-sql*"))
         (cols (vector
                '(:name "id" :raw_type "int" :kind "int" :nullable :json-false)
                '(:name "owner" :raw_type "text" :kind "string" :nullable t)))
         (rows (vector
                (vector 30 "Alice")
                (vector 10 "Bob")
                (vector 5 "alice_smith")
                (vector 20 "Charlie")))
         (res-buf nil))
    (unwind-protect
        (progn
          (setq res-buf (sequ-el-results-display
                         (sequ-el-test--make-result cols rows)
                         (list :conn-id "local" :sql "SELECT *" :source-buffer src-buf)
                         t))
          (with-current-buffer res-buf
            (sequ-el-results-filter "ALICE")
            (should (equal (sequ-el-results--visible-column-values 0) '(30 5)))
            (should (string-match-p "2/4 rows" (sequ-el-results--header-line)))
            (should (string-match-p "\\[filter: ALICE\\]" (sequ-el-results--header-line)))
            ;; Sorting works over filtered subset
            (goto-char (point-min))
            (sequ-el-results-cycle-sort)
            (should (equal (sequ-el-results--visible-column-values 0) '(5 30)))
            ;; Clear filter restores all 4 rows (keeping active sort)
            (sequ-el-results-clear-filter)
            (should (equal (sequ-el-results--visible-column-values 0) '(5 10 20 30)))))
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest sequ-el-test-results-yank-helpers ()
  "Yank helpers format raw untruncated cells, CSV escaping, SQL IN, and Python lists."
  (let* ((src-buf (generate-new-buffer " *sequ-el-yank-sql*"))
         (long-text (make-string 100 ?z))
         (cols (vector
                '(:name "id" :raw_type "int" :kind "int" :nullable t)
                '(:name "name" :raw_type "text" :kind "string" :nullable t)
                '(:name "note" :raw_type "text" :kind "string" :nullable t)))
         (rows (vector
                (vector 1 "O'Brien" long-text)
                (vector 2 "hello, \"world\"" "line1\nline2")
                (vector nil "O'Brien" nil)
                (vector 1 "alice" "ok")))
         (res-buf nil))
    (unwind-protect
        (progn
          (setq res-buf (sequ-el-results-display
                         (sequ-el-test--make-result cols rows)
                         (list :conn-id "local" :sql "SELECT *" :source-buffer src-buf)
                         t))
          (with-current-buffer res-buf
            ;; `y' yanks full 100-char raw string despite 48-char grid display width
            (sequ-el-results--goto-column 2)
            (should (equal (sequ-el-results-yank-cell) long-text))
            (should (equal (current-kill 0 t) long-text))

            ;; `Y' RFC 4180 CSV escaping on row 1 (comma, quotes, newline)
            (forward-line 1)
            (should (equal (sequ-el-results-yank-row-csv)
                           "2,\"hello, \"\"world\"\"\",\"line1\nline2\""))

            ;; `I' SQL IN (...) on numeric col 0 (deduped, NULL omitted)
            (sequ-el-results--goto-column 0)
            (should (equal (sequ-el-results-yank-column-sql-in) "IN (1, 2)"))

            ;; `I' SQL IN (...) on string col 1 (escaped quotes, deduped)
            (sequ-el-results--goto-column 1)
            (should (equal (sequ-el-results-yank-column-sql-in)
                           "IN ('O''Brien', 'hello, \"world\"', 'alice')"))

            ;; `P' Python list on col 0 (preserves None)
            (sequ-el-results--goto-column 0)
            (should (equal (sequ-el-results-yank-column-python-list)
                           "[1, 2, None, 1]"))

            ;; `P' Python list on col 2 (escapes newline, preserves None)
            (sequ-el-results--goto-column 2)
            (should (equal (sequ-el-results--format-column-python-list
                            '("O'Brien" "a\nb" nil t :json-false))
                           "['O\\'Brien', 'a\\nb', None, True, False]"))))
      (when (buffer-live-p res-buf) (kill-buffer res-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest sequ-el-test-record-and-cell-viewers ()
  "Vertical record view (`v') and cell viewer (`RET') inspect full row/cell contents."
  (let* ((src-buf (generate-new-buffer " *sequ-el-rec-sql*"))
         (cols (vector
                '(:name "id" :raw_type "int8" :kind "int" :nullable :json-false)
                '(:name "meta" :raw_type "jsonb" :kind "json" :nullable t)
                '(:name "notes" :raw_type "text" :kind "string" :nullable t)))
         (rows (vector
                (vector 42 "{\"a\":1,\"b\":2}" "first line\nsecond line")))
         (result (list :columns cols
                       :rows rows
                       :truncated_cells [[0 2]]
                       :row_count 1
                       :has_more :json-false
                       :exec_ms 5
                       :fetch_ms 1
                       :payload_bytes 128
                       :warnings []))
         (res-buf nil)
         (rec-buf nil)
         (cell-buf nil))
    (unwind-protect
        (progn
          (setq res-buf (sequ-el-results-display
                         result
                         (list :conn-id "local" :sql "SELECT *" :source-buffer src-buf)
                         t))
          (with-current-buffer res-buf
            (goto-char (point-min))
            (setq rec-buf (sequ-el-record-view-row t))
            (with-current-buffer rec-buf
              (should (derived-mode-p 'sequ-el-record-mode))
              (should buffer-read-only)
              (let ((txt (buffer-string)))
                (should (string-match-p "Column" txt))
                (should (string-match-p "Type" txt))
                (should (string-match-p "Value" txt))
                (should (string-match-p "int8" txt))
                (should (string-match-p "first line" txt))
                (should (string-match-p "second line" txt)))
              (goto-char (point-min))
              (search-forward "first line")
              (should (equal (sequ-el-record-yank-value) "first line\nsecond line")))

            ;; Cell viewer on JSON column pretty-prints JSON
            (sequ-el-results--goto-column 1)
            (setq cell-buf (sequ-el-record-view-cell t))
            (with-current-buffer cell-buf
              (should (derived-mode-p 'sequ-el-cell-view-mode))
              (should (string-match-p "\"a\": 1" (buffer-string)))
              (should (equal (sequ-el-cell-view-yank) "{\"a\":1,\"b\":2}")))

            ;; Cell viewer on wire-truncated cell shows [wire-truncated] in header-line
            (sequ-el-results--goto-column 2)
            (setq cell-buf (sequ-el-record-view-cell t))
            (with-current-buffer cell-buf
              (should (string-match-p "\\[wire-truncated\\]"
                                      (format "%s" header-line-format)))
              (should (equal (sequ-el-cell-view-yank) "first line\nsecond line")))))
      (dolist (b (list cell-buf rec-buf res-buf src-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest sequ-el-test-results-sort-1000-rows-under-15ms ()
  "Sorting 1,000 rows completes in under 15ms."
  (let* ((nrows 1000)
         (cols (vector
                '(:name "n" :raw_type "int" :kind "int" :nullable t)
                '(:name "s" :raw_type "text" :kind "string" :nullable t)))
         (rows (make-vector nrows nil))
         (idx-list nil))
    (dotimes (i nrows)
      (push i idx-list)
      (aset rows i
            (vector (if (zerop (mod i 25)) nil (mod (* i 7919) 10000))
                    (format "str_%04d" (mod (* i 3571) 10000)))))
    (setq idx-list (nreverse idx-list))
    (let* ((t0 (float-time))
           (sorted-num (sequ-el-results--sort-indices rows cols idx-list '(0 . asc)))
           (t1 (float-time))
           (sorted-str (sequ-el-results--sort-indices rows cols idx-list '(1 . desc)))
           (t2 (float-time))
           (num-ms (* 1000.0 (- t1 t0)))
           (str-ms (* 1000.0 (- t2 t1))))
      (message "sequ-el 1000-row sort time: numeric=%.2f ms, string=%.2f ms" num-ms str-ms)
      (should (< num-ms 15.0))
      (should (< str-ms 15.0))
      (should (= (length sorted-num) nrows))
      (should (= (length sorted-str) nrows))
      ;; Verify NULLs were pushed to the very end
      (should (null (aref (aref rows (aref sorted-num (1- nrows))) 0)))
      (should (numberp (aref (aref rows (aref sorted-num 0)) 0))))))

(ert-deftest sequ-el-test-results-grid-keybindings ()
  "All M2.1 grid bindings are present in `sequ-el-results-mode-map'."
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "s")) #'sequ-el-results-cycle-sort))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "f")) #'sequ-el-results-filter))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "F")) #'sequ-el-results-clear-filter))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "y")) #'sequ-el-results-yank-cell))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "Y")) #'sequ-el-results-yank-row-csv))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "I")) #'sequ-el-results-yank-column-sql-in))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "P"))
              #'sequ-el-results-yank-column-python-list))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "v")) #'sequ-el-record-view-row))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "RET")) #'sequ-el-record-view-cell))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "[")) #'sequ-el-results-history-prev))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "]")) #'sequ-el-results-history-next))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "g")) #'sequ-el-results-rerun))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "q")) #'quit-window)))

;;; M2.2 Credential Helpers, File-Local Pinning & Safety Guardrails Tests

(ert-deftest sequ-el-test-credential-helpers ()
  "Pass and macOS Keychain helpers return lazy lambdas and resolve cleanly."
  (require 'auth-source-pass)
  (let ((pass-calls 0)
        (keychain-args nil))
    (cl-letf (((symbol-function 'auth-source-pass-get)
               (lambda (key entry)
                 (setq pass-calls (1+ pass-calls))
                 (should (eq key 'secret))
                 (should (equal entry "db/prod"))
                 "pass-pw-123"))
              ((symbol-function 'call-process)
               (lambda (prog _infile _dest _display &rest args)
                 (should (equal prog sequ-el-keychain-executable))
                 (setq keychain-args args)
                 (insert "kc-pw-456\n")
                 0)))
      (let ((pass-fn (sequ-el-pass-secret "db/prod"))
            (kc-fn (sequ-el-keychain-secret "prod-pg" "analyst")))
        ;; Lazy: not called at construction time
        (should (= pass-calls 0))
        (should (null keychain-args))
        ;; Invoked on connect-time resolution
        (should (equal (funcall pass-fn) "pass-pw-123"))
        (should (= pass-calls 1))
        (should (equal (funcall kc-fn) "kc-pw-456"))
        (should (equal keychain-args
                       '("find-generic-password" "-w" "-s" "prod-pg" "-a" "analyst")))))))

(ert-deftest sequ-el-test-file-local-connection-pinning ()
  "Detect `-- sequ-el: conn=<id>' within top 10 lines and auto-bind on mode activation."
  (with-temp-buffer
    (insert "-- Analytics scratchpad\n-- sequ-el: conn=prod-pg\nSELECT 1;\n")
    (should (equal (sequ-el-detect-pinned-connection) "prod-pg"))
    (sql-mode)
    (should (equal sequ-el-current-connection "prod-pg")))
  ;; Line 11+ must be ignored
  (with-temp-buffer
    (dotimes (_ 10) (insert "-- header line\n"))
    (insert "-- sequ-el: conn=too-late\nSELECT 1;\n")
    (should (null (sequ-el-detect-pinned-connection)))))

(ert-deftest sequ-el-test-write-guardrail-read-only-and-prompt ()
  "DROP/DELETE blocked on :read-only t and prompted via yes-or-no-p on writable conns."
  ;; Lexer detection accuracy
  (should (equal (sequ-el-detect-mutating-keyword "DROP TABLE users") "DROP"))
  (should (equal (sequ-el-detect-mutating-keyword
                  "-- lead\nWITH c AS (SELECT 1) DELETE FROM users")
                 "DELETE"))
  (should (null (sequ-el-detect-mutating-keyword
                 "SELECT 'DROP TABLE users' -- DELETE FROM users")))

  (let ((sequ-el-connections
         '(("ro-db" :dialect "sqlite" :params (:database ":memory:") :read-only t)
           ("rw-db" :dialect "sqlite" :params (:database ":memory:") :read-only nil)))
        (prompted nil)
        (rpc-called nil))
    ;; Read-only connection hard-blocks DROP/DELETE without prompting or calling RPC
    (cl-letf (((symbol-function 'yes-or-no-p)
               (lambda (msg) (push msg prompted) t))
              ((symbol-function 'sequ-el-rpc-execute)
               (lambda (&rest _args) (setq rpc-called t) "t-1")))
      (with-temp-buffer
        (setq sequ-el-current-connection "ro-db")
        (should-error (sequ-el--execute-sql "DROP TABLE events") :type 'user-error)
        (should-error (sequ-el--execute-sql "DELETE FROM events WHERE id = 1") :type 'user-error)
        (should (null prompted))
        (should (null rpc-called))))

    ;; Writable connection prompts yes-or-no-p: declining aborts without RPC
    (setq prompted nil rpc-called nil)
    (cl-letf (((symbol-function 'yes-or-no-p)
               (lambda (msg) (push msg prompted) nil))
              ((symbol-function 'sequ-el-rpc-execute)
               (lambda (&rest _args) (setq rpc-called t) "t-2")))
      (with-temp-buffer
        (setq sequ-el-current-connection "rw-db")
        (should-error (sequ-el--execute-sql "DELETE FROM events") :type 'user-error)
        (should (= (length prompted) 1))
        (should (null rpc-called))))

    ;; Writable connection prompts yes-or-no-p: accepting proceeds to RPC
    (setq prompted nil rpc-called nil)
    (cl-letf (((symbol-function 'yes-or-no-p)
               (lambda (msg) (push msg prompted) t))
              ((symbol-function 'sequ-el-rpc-execute)
               (lambda (&rest _args) (setq rpc-called t) "t-3")))
      (with-temp-buffer
        (setq sequ-el-current-connection "rw-db")
        (sequ-el--execute-sql "DELETE FROM events")
        (should (= (length prompted) 1))
        (should rpc-called)))))

;;; M3.2 Zero-IPC Corfu CAPF, Alias & CTE Resolution Tests

(defun sequ-el-test--sample-schemas-payload ()
  "Return a realistic JSON-RPC decoded `:schemas' plist for CAPF tests."
  (list :public
        (list :tables
              (list :users
                    (vector '(:name "id" :raw_type "bigint" :kind "int" :nullable :json-false)
                            '(:name "email" :raw_type "text" :kind "string" :nullable :json-false)
                            '(:name "created_at" :raw_type "timestamptz" :kind "datetime" :nullable t))
                    :orders
                    (vector '(:name "order_id" :raw_type "bigint" :kind "int" :nullable :json-false)
                            '(:name "user_id" :raw_type "bigint" :kind "int" :nullable :json-false)
                            '(:name "total" :raw_type "numeric(12,2)" :kind "decimal" :nullable t)))
              :views
              (list :active_users
                    (vector '(:name "id" :raw_type "bigint" :kind "int" :nullable :json-false)
                            '(:name "email" :raw_type "text" :kind "string" :nullable t)))
              :functions
              (vector '(:name "calc_tax" :arguments "numeric" :return_type "numeric")))
        :analytics
        (list :tables
              (list :payments
                    (vector '(:name "payment_id" :raw_type "uuid" :kind "string" :nullable :json-false)
                            '(:name "order_id" :raw_type "bigint" :kind "int" :nullable :json-false)
                            '(:name "amount" :raw_type "numeric(12,2)" :kind "decimal" :nullable t)))
              :views nil
              :functions [])))

(ert-deftest sequ-el-test-capf-qualified-names ()
  "CAPF completes `schema.' -> tables/views and `schema.table.' -> annotated columns."
  (unwind-protect
      (progn
        (sequ-el-capf-hydrate "capf-conn" (sequ-el-test--sample-schemas-payload))
        (with-temp-buffer
          (sql-mode)
          (setq sequ-el-current-connection "capf-conn")
          (should (memq #'sequ-el-capf completion-at-point-functions))

          ;; `schema.' -> tables, views, functions
          (insert "SELECT * FROM public.")
          (let* ((res (sequ-el-capf))
                 (cands (nth 2 res))
                 (ann-fn (plist-get (nthcdr 3 res) :annotation-function)))
            (should res)
            (should (= (nth 0 res) (point)))
            (should (member "users" cands))
            (should (member "orders" cands))
            (should (member "active_users" cands))
            (should (string-match-p "table"
                                    (funcall ann-fn (car (member "users" cands)))))
            (should (string-match-p "view"
                                    (funcall ann-fn (car (member "active_users" cands))))))

          ;; `schema.table.' -> columns with type annotations
          (erase-buffer)
          (insert "SELECT public.users.em FROM public.users")
          (goto-char (point-min))
          (search-forward "public.users.em")
          (let* ((res (sequ-el-capf))
                 (cands (nth 2 res))
                 (ann-fn (plist-get (nthcdr 3 res) :annotation-function)))
            (should res)
            (should (equal (buffer-substring-no-properties (nth 0 res) (nth 1 res)) "em"))
            (should (equal cands '("id" "email" "created_at")))
            (should (string-match-p "text \\[NOT NULL\\]"
                                    (funcall ann-fn (car (member "email" cands))))))))
    (sequ-el-capf-clear-cache "capf-conn")))

(ert-deftest sequ-el-test-capf-aliases-and-multi-join ()
  "CAPF resolves aliases with and without `AS' across multi-join queries."
  (unwind-protect
      (progn
        (sequ-el-capf-hydrate "capf-join" (sequ-el-test--sample-schemas-payload))
        (with-temp-buffer
          (sql-mode)
          (setq sequ-el-current-connection "capf-join")
          (insert (concat
                   "SELECT u., o., p.\n"
                   "FROM public.users u\n"
                   "INNER JOIN public.orders AS o ON u.id = o.user_id\n"
                   "LEFT OUTER JOIN analytics.payments p ON o.order_id = p.order_id\n"
                   "WHERE u.id > 0;"))
          ;; Alias without AS: `u.' -> users columns
          (goto-char (point-min))
          (search-forward "u.")
          (should (equal (nth 2 (sequ-el-capf)) '("id" "email" "created_at")))

          ;; Alias with AS: `o.' -> orders columns
          (search-forward "o.")
          (should (equal (nth 2 (sequ-el-capf)) '("order_id" "user_id" "total")))

          ;; Second schema alias without AS: `p.' -> payments columns
          (search-forward "p.")
          (should (equal (nth 2 (sequ-el-capf)) '("payment_id" "order_id" "amount")))

          ;; SQL keyword after table name (WHERE) must NOT become an alias
          (let* ((ctx (sequ-el-capf-parse-statement-context
                       "SELECT * FROM public.users WHERE id = 1"
                       (sequ-el-capf-get-cache "capf-join")))
                 (aliases (plist-get ctx :aliases)))
            (should (null (gethash "where" aliases)))
            (should (gethash "users" aliases)))))
    (sequ-el-capf-clear-cache "capf-join")))

(ert-deftest sequ-el-test-capf-ctes ()
  "CAPF resolves CTE projections (inferred & explicit column lists) and CTE aliases."
  (unwind-protect
      (progn
        (sequ-el-capf-hydrate "capf-cte" (sequ-el-test--sample-schemas-payload))
        (with-temp-buffer
          (sql-mode)
          (setq sequ-el-current-connection "capf-cte")
          (insert (concat
                   "WITH active AS (\n"
                   "  SELECT u.id, u.email AS user_email\n"
                   "  FROM public.users u\n"
                   "),\n"
                   "summary(uid, order_cnt) AS (\n"
                   "  SELECT a.id, COUNT(*)\n"
                   "  FROM active a\n"
                   ")\n"
                   "SELECT act., s.\n"
                   "FROM active act\n"
                   "JOIN summary s ON act.id = s.uid;"))
          ;; CTE alias `act.' -> inferred columns inheriting base types
          (goto-char (point-min))
          (search-forward "act.")
          (let* ((res (sequ-el-capf))
                 (cands (nth 2 res))
                 (ann-fn (plist-get (nthcdr 3 res) :annotation-function)))
            (should (equal cands '("id" "user_email")))
            (should (string-match-p "bigint" (funcall ann-fn (car cands))))
            (should (string-match-p "text" (funcall ann-fn (cadr cands)))))

          ;; Explicit column list CTE alias `s.' -> uid, order_cnt
          (search-forward "s.")
          (should (equal (nth 2 (sequ-el-capf)) '("uid" "order_cnt")))))
    (sequ-el-capf-clear-cache "capf-cte")))

(ert-deftest sequ-el-test-capf-zero-ipc-under-5ms ()
  "CAPF completes in <5ms with zero IPC calls and binds `SPC m R' to refresh."
  (should (eq (lookup-key sequ-el-localleader-map (kbd "R")) #'sequ-el-refresh-schema))
  (let ((tables nil))
    ;; Build a 50-table x 20-column schema (1,000 columns)
    (dotimes (i 50)
      (let ((cols (make-vector 20 nil)))
        (dotimes (c 20)
          (aset cols c (list :name (format "col_%02d" c)
                             :raw_type "bigint"
                             :kind "int"
                             :nullable t)))
        (setq tables (append tables (list (intern (format ":tbl_%02d" i)) cols)))))
    (unwind-protect
        (progn
          (sequ-el-capf-hydrate "capf-perf"
                                (list :analytics (list :tables tables :views nil :functions [])))
          (cl-letf (((symbol-function 'sequ-el-rpc-request-async)
                     (lambda (&rest _args) (error "IPC forbidden during CAPF!")))
                    ((symbol-function 'sequ-el-rpc-request-sync)
                     (lambda (&rest _args) (error "IPC forbidden during CAPF!"))))
            (with-temp-buffer
              (sql-mode)
              (setq sequ-el-current-connection "capf-perf")
              (insert "SELECT t. FROM analytics.tbl_25 t WHERE t.col_00 > 0")
              (goto-char (point-min))
              (search-forward "t.")
              (let* ((t0 (float-time))
                     (res (sequ-el-capf))
                     (elapsed-ms (* 1000.0 (- (float-time) t0))))
                (message "sequ-el CAPF latency (1,000 cached cols): %.2f ms" elapsed-ms)
                (should (= (length (nth 2 res)) 20))
                (should (< elapsed-ms 5.0)))
              ;; Inside a SQL string literal, CAPF returns nil
              (erase-buffer)
              (insert "SELECT 'analytics.'")
              (backward-char 1)
              (should (null (sequ-el-capf))))))
      (sequ-el-capf-clear-cache "capf-perf"))))

;;; M3.3 Dedicated Explorer Side Buffer & Fuzzy Table Finder Tests

(ert-deftest sequ-el-test-explorer-hierarchy-and-actions ()
  "Explorer renders cached hierarchy with zero IPC and supports TAB, y, d, r, and keybindings."
  (should (eq (lookup-key sequ-el-localleader-map (kbd "t")) #'sequ-el-explorer-toggle))
  (should (eq (lookup-key sequ-el-localleader-map (kbd "f")) #'sequ-el-find-table))
  (should (eq (lookup-key sequ-el-explorer-mode-map (kbd "RET")) #'sequ-el-explorer-ret))
  (should (eq (lookup-key sequ-el-explorer-mode-map (kbd "y")) #'sequ-el-explorer-yank))
  (should (eq (lookup-key sequ-el-explorer-mode-map (kbd "r")) #'sequ-el-explorer-refresh))
  (should (eq (lookup-key sequ-el-explorer-mode-map (kbd "d")) #'sequ-el-explorer-describe))

  (let ((sequ-el-connections '(("exp-conn" :dialect "postgres")))
        (src-buf (generate-new-buffer " *sequ-el-exp-sql*"))
        (refreshed-conn nil)
        (exp-buf nil)
        (desc-buf nil))
    (unwind-protect
        (progn
          (sequ-el-capf-hydrate "exp-conn" (sequ-el-test--sample-schemas-payload))
          (with-current-buffer src-buf
            (sql-mode)
            (setq sequ-el-current-connection "exp-conn")
            (cl-letf (((symbol-function 'sequ-el-rpc-request-async)
                       (lambda (&rest _args) (error "Explorer render must not call RPC!"))))
              (setq exp-buf (sequ-el-explorer-open t))))

          (with-current-buffer exp-buf
            (should (derived-mode-p 'sequ-el-explorer-mode))
            (should buffer-read-only)
            (let ((txt (buffer-string)))
              (should (string-match-p "exp-conn" txt))
              (should (string-match-p "public" txt))
              (should (string-match-p "Tables" txt))
              (should (string-match-p "Views" txt))
              (should (string-match-p "Functions" txt))
              (should (string-match-p "users" txt))
              (should (string-match-p "active_users" txt)))

            ;; Navigate to `users' table, expand columns via TAB, verify `name : type'
            (goto-char (point-min))
            (search-forward "users")
            (should (equal (sequ-el-explorer-yank) "public.users"))
            (sequ-el-explorer-toggle-node)
            (should (string-match-p "email : text NOT NULL" (buffer-string)))
            (should (string-match-p "id : bigint NOT NULL" (buffer-string)))

            ;; Describe `users' via `d'
            (setq desc-buf (sequ-el-explorer-describe t))
            (with-current-buffer desc-buf
              (let ((dtxt (buffer-string)))
                (should (string-match-p "Column" dtxt))
                (should (string-match-p "bigint" dtxt))
                (should (string-match-p "Nullable" dtxt))))

            ;; Refresh via `r' delegates to `sequ-el-refresh-schema' with node's conn-id
            (cl-letf (((symbol-function 'sequ-el-refresh-schema)
                       (lambda (&optional cid) (setq refreshed-conn cid))))
              (sequ-el-explorer-refresh))
            (should (equal refreshed-conn "exp-conn"))

            ;; Navigate to `active_users' view and yank qualified name
            (goto-char (point-min))
            (search-forward "active_users")
            (should (equal (sequ-el-explorer-yank) "public.active_users"))))
      (sequ-el-capf-clear-cache "exp-conn")
      (dolist (b (list desc-buf exp-buf src-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest sequ-el-test-explorer-live-preview-and-find-table ()
  "Explorer `RET' and `sequ-el-find-table' preview live SQLite tables in `sequ-el-results-mode'."
  (let* ((sequ-el-connections '(("ert-exp" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-find-sql*"))
         (res-buf nil))
    (unwind-protect
        (progn
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-exp"))
          (sequ-el-rpc-request-sync
           'query/execute
           (list :task_id "seed-1" :conn_id "ert-exp"
                 :sql "CREATE TABLE items (id INTEGER NOT NULL, label TEXT)"))
          (sequ-el-rpc-request-sync
           'query/execute
           (list :task_id "seed-2" :conn_id "ert-exp"
                 :sql "INSERT INTO items VALUES (1, 'alpha'), (2, 'beta'), (3, 'gamma')"))
          (let ((ref (sequ-el-rpc-request-sync
                      'schema/refresh
                      (list :task_id "ref-exp" :conn_id "ert-exp" :schemas ["main"]))))
            (sequ-el-capf-hydrate "ert-exp" (plist-get ref :schemas)))

          (with-current-buffer src-buf
            (sql-mode)
            (setq sequ-el-current-connection "ert-exp")

            ;; Prefix arg inserts qualified schema.table at point
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _args) "main.items")))
              (sequ-el-find-table t))
            (should (equal (buffer-string) "main.items"))

            ;; Normal `sequ-el-find-table' opens top-500 preview in `sequ-el-results-mode'
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _args) "main.items"))
                      ((symbol-function 'display-buffer) #'ignore))
              (sequ-el-find-table))
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (null sequ-el--results-buffer) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (setq res-buf sequ-el--results-buffer)
            (should (buffer-live-p res-buf))
            (with-current-buffer res-buf
              (should (derived-mode-p 'sequ-el-results-mode))
              (should (= (length sequ-el--rows) 3))
              (should (equal (sequ-el-results--visible-column-values 1)
                             '("alpha" "beta" "gamma"))))))
      (sequ-el-rpc-stop-server)
      (sequ-el-capf-clear-cache "ert-exp")
      (dolist (b (list res-buf src-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

;;; M4.1 Streaming Backend Export Tests

(ert-deftest sequ-el-test-export-bindings-and-live-csv ()
  "Verify `SPC m x' / `x' bindings and live end-to-end SQLite CSV export."
  (should (eq (lookup-key sequ-el-localleader-map (kbd "x")) #'sequ-el-export))
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "x")) #'sequ-el-export))

  (let* ((tmp-csv (make-temp-file "sequ-el-export-" nil ".csv"))
         (sequ-el-connections '(("ert-exp-csv" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-exp-csv-sql*")))
    (unwind-protect
        (progn
          (delete-file tmp-csv)
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-exp-csv"))
          (with-current-buffer src-buf
            (sql-mode)
            (setq sequ-el-current-connection "ert-exp-csv")
            (insert (concat
                     "WITH RECURSIVE seq(n) AS ("
                     "  SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 25"
                     ") SELECT n, 'item_' || n AS label FROM seq;"))
            (goto-char (point-min))
            (sequ-el-export "csv" "full" tmp-csv)
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (not (file-exists-p tmp-csv)) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            ;; Wait briefly for file write + RPC completion
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (> (length (sequ-el-rpc-active-tasks)) 0)
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (file-exists-p tmp-csv))
            (with-temp-buffer
              (insert-file-contents tmp-csv)
              (let ((lines (split-string (string-trim (buffer-string)) "\n")))
                (should (= (length lines) 26))
                (should (equal (car lines) "n,label"))
                (should (equal (car (last lines)) "25,item_25"))))))
      (sequ-el-rpc-stop-server)
      (when (file-exists-p tmp-csv) (delete-file tmp-csv))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

;;; M4.2 One-Key Column Profiler Tests

(ert-deftest sequ-el-test-profile-client-numeric-string-date ()
  "Client-side column profile (`p') computes exact stats for numeric, string, and date cols."
  (should (eq (lookup-key sequ-el-results-mode-map (kbd "p")) #'sequ-el-record-profile-column))

  ;; Direct stats accuracy checks (including odd & even median)
  (let ((even-stats (sequ-el-record--compute-profile '(10 20 30 40) "int")))
    (should (= (plist-get even-stats :mean) 25.0))
    (should (= (plist-get even-stats :median) 25.0)))

  (let* ((src-buf (generate-new-buffer " *sequ-el-prof-sql*"))
         (cols (vector
                '(:name "score" :raw_type "int8" :kind "int" :nullable t)
                '(:name "region" :raw_type "text" :kind "string" :nullable t)
                '(:name "event_date" :raw_type "date" :kind "date" :nullable t)))
         (rows (vector
                (vector 10 "west" "2026-03-01")
                (vector 20 "east" "2026-01-15")
                (vector 20 "east" "2026-01-15")
                (vector 40 "north" "2026-02-10")
                (vector nil nil nil)
                (vector 100 "east" "2026-01-20")))
         (res-buf nil)
         (prof-buf nil))
    (unwind-protect
        (progn
          (setq res-buf (sequ-el-results-display
                         (sequ-el-test--make-result cols rows)
                         (list :conn-id "local" :sql "SELECT *" :source-buffer src-buf)
                         t))
          (with-current-buffer res-buf
            ;; Numeric column `score'
            (sequ-el-results--goto-column 0)
            (setq prof-buf (sequ-el-record-profile-column nil t))
            (with-current-buffer prof-buf
              (should (derived-mode-p 'sequ-el-profile-mode))
              (should buffer-read-only)
              (let ((txt (buffer-string)))
                (should (string-match-p "Rows[ \t]*|[ \t]*6" txt))
                (should (string-match-p "NULLs[ \t]*|[ \t]*1 (16\\.7%)" txt))
                (should (string-match-p "Distinct[ \t]*|[ \t]*4" txt))
                (should (string-match-p "Min[ \t]*|[ \t]*10" txt))
                (should (string-match-p "Max[ \t]*|[ \t]*100" txt))
                (should (string-match-p "Mean[ \t]*|[ \t]*38\\.00" txt))
                (should (string-match-p "Median[ \t]*|[ \t]*20\\.00" txt))
                (should (string-match-p "20[ \t]*|[ \t]*2" txt))))

            ;; String column `region'
            (sequ-el-results--goto-column 1)
            (setq prof-buf (sequ-el-record-profile-column nil t))
            (with-current-buffer prof-buf
              (let ((txt (buffer-string)))
                (should (string-match-p "Distinct[ \t]*|[ \t]*3" txt))
                (should (string-match-p "Min Length[ \t]*|[ \t]*4" txt))
                (should (string-match-p "Max Length[ \t]*|[ \t]*5" txt))
                (should (string-match-p "east[ \t]*|[ \t]*3" txt))))

            ;; Date column `event_date'
            (sequ-el-results--goto-column 2)
            (setq prof-buf (sequ-el-record-profile-column nil t))
            (with-current-buffer prof-buf
              (let ((txt (buffer-string)))
                (should (string-match-p "Min[ \t]*|[ \t]*2026-01-15" txt))
                (should (string-match-p "Max[ \t]*|[ \t]*2026-03-01" txt))
                (should (string-match-p "2026-01-15[ \t]*|[ \t]*2" txt))))))
      (dolist (b (list prof-buf res-buf src-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest sequ-el-test-profile-server-side-sqlite ()
  "Server-side profile (`C-u p') aggregates the full query beyond preview limit."
  (let* ((sequ-el-connections '(("ert-prof-srv" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-prof-srv-sql*"))
         (res-buf nil)
         (prof-buf nil))
    (unwind-protect
        (progn
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-prof-srv"))
          (sequ-el-rpc-request-sync
           'query/execute
           (list :task_id "prof-seed-1" :conn_id "ert-prof-srv"
                 :sql "CREATE TABLE metrics (val INTEGER, cat TEXT)"))
          (sequ-el-rpc-request-sync
           'query/execute
           (list :task_id "prof-seed-2" :conn_id "ert-prof-srv"
                 :sql (concat
                       "WITH RECURSIVE s(n) AS ("
                       "  SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 20"
                       ") INSERT INTO metrics(val, cat) "
                       "SELECT CASE WHEN n % 5 = 0 THEN NULL ELSE n * 10 END, "
                       "       CASE WHEN n <= 12 THEN 'top_cat' ELSE 'other' END "
                       "FROM s")))
          ;; Preview only 5 rows, then run server-side profile across all 20 rows
          (let ((preview (sequ-el-rpc-request-sync
                          'query/execute
                          (list :task_id "prof-prev" :conn_id "ert-prof-srv"
                                :sql "SELECT val, cat FROM metrics"
                                :limit 5))))
            (setq res-buf (sequ-el-results-display
                           preview
                           (list :conn-id "ert-prof-srv"
                                 :sql "SELECT val, cat FROM metrics;"
                                 :source-buffer src-buf
                                 :limit 5)
                           t)))
          (when (get-buffer sequ-el-profile-buffer-name)
            (kill-buffer sequ-el-profile-buffer-name))
          (with-current-buffer res-buf
            (sequ-el-results--goto-column 0)
            (sequ-el-record-profile-column t t))
          (let ((deadline (+ (float-time) 5.0)))
            (while (and (or (null (get-buffer sequ-el-profile-buffer-name))
                            (> (length (sequ-el-rpc-active-tasks)) 0))
                        (< (float-time) deadline))
              (accept-process-output nil 0.05)))
          (setq prof-buf (get-buffer sequ-el-profile-buffer-name))
          (should (buffer-live-p prof-buf))
          (with-current-buffer prof-buf
            (let ((txt (buffer-string)))
              (should (string-match-p "Scope[ \t]*|[ \t]*server-side" txt))
              (should (string-match-p "Rows[ \t]*|[ \t]*20" txt))
              (should (string-match-p "NULLs[ \t]*|[ \t]*4 (20\\.0%)" txt))
              (should (string-match-p "Distinct[ \t]*|[ \t]*16" txt))
              (should (string-match-p "Min[ \t]*|[ \t]*10" txt))
              (should (string-match-p "Max[ \t]*|[ \t]*190" txt)))))
      (sequ-el-rpc-stop-server)
      (dolist (b (list prof-buf res-buf src-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

;;; M5.3 Reauthenticating Connection Status Tests

(ert-deftest sequ-el-test-status-reauthenticating-notification ()
  "Mode-line displays `reauthenticating' badge and clears cleanly on `connected'."
  (unwind-protect
      (progn
        (sequ-el-status-reset)
        (sequ-el-status-on-connection-status
         (list :conn_id "fabric-dw" :state "reauthenticating" :detail "Refreshing token"))
        (should (string-match-p "reauthenticating \\[fabric-dw\\]"
                                (sequ-el-status-mode-line-string)))
        (sequ-el-status-on-connection-status
         (list :conn_id "fabric-dw" :state "connected" :detail "Fabric 12.0"))
        (should (equal (sequ-el-status-mode-line-string) "")))
    (sequ-el-status-reset)))

;;; M6.1 Dialect-Aware EXPLAIN & EXPLAIN ANALYZE Tests

(ert-deftest sequ-el-test-explain-estimate-and-analyze-prompt ()
  "Verify `SPC m E' estimate, `C-u SPC m E' analyze confirmation prompt, and plan buffer."
  (should (eq (lookup-key sequ-el-localleader-map (kbd "E")) #'sequ-el-explain))

  (let* ((sequ-el-connections '(("ert-exp-plan" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-explain-sql*"))
         (exp-buf nil))
    (unwind-protect
        (progn
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-exp-plan"))
          (sequ-el-rpc-request-sync
           'query/execute
           (list :task_id "ex-seed" :conn_id "ert-exp-plan"
                 :sql "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)"))

          (with-current-buffer src-buf
            (sql-mode)
            (setq sequ-el-current-connection "ert-exp-plan")
            (insert "SELECT id, name FROM items WHERE id = 1;")
            (goto-char (point-min))

            ;; Estimate (`SPC m E'): runs without prompt
            (when (get-buffer sequ-el-explain-buffer-name)
              (kill-buffer sequ-el-explain-buffer-name))
            (sequ-el-explain nil t)
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (or (null (get-buffer sequ-el-explain-buffer-name))
                              (> (length (sequ-el-rpc-active-tasks)) 0))
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (setq exp-buf (get-buffer sequ-el-explain-buffer-name))
            (should (buffer-live-p exp-buf))
            (with-current-buffer exp-buf
              (should (derived-mode-p 'sequ-el-explain-mode))
              (should (string-match-p "QUERY PLAN" (buffer-string)))
              (should (string-match-p "SEARCH items" (buffer-string))))

            ;; Analyze (`C-u SPC m E'): declining prompt aborts cleanly
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _args) nil)))
              (should-error (sequ-el-explain t t) :type 'user-error))

            ;; Analyze (`C-u SPC m E'): accepting prompt runs and shows Actual execution
            (kill-buffer exp-buf)
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _args) t)))
              (sequ-el-explain t t))
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (or (null (get-buffer sequ-el-explain-buffer-name))
                              (> (length (sequ-el-rpc-active-tasks)) 0))
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (setq exp-buf (get-buffer sequ-el-explain-buffer-name))
            (should (buffer-live-p exp-buf))
            (with-current-buffer exp-buf
              (should (string-match-p "Actual execution:" (buffer-string))))))
      (sequ-el-rpc-stop-server)
      (dolist (b (list exp-buf src-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

;;; M6.2 Bind Parameter Extraction, Memory & Prompting Tests

(ert-deftest sequ-el-test-bind-param-extraction-and-parsing ()
  "Extract :param, @param, and %(param)s while ignoring ::casts, @@globals, and literals."
  (let ((sql (concat
              "-- :ignored_comment\n"
              "/* /* :nested_ignored */ @still_comment */\n"
              "SELECT created_at::date, ':in_str', $$@in_dollar$$, @@ROWCOUNT\n"
              "FROM events WHERE id >= :min_id AND id <= @max_id "
              "AND name LIKE %(pat)s AND id <> :min_id")))
    (should (equal (sequ-el-extract-bind-params sql) '("min_id" "max_id" "pat"))))
  ;; Typed parsing preserves leading zeros while typing clean numbers & NULL
  (should (null (sequ-el--parse-param-value "NULL")))
  (should (eql (sequ-el--parse-param-value "42") 42))
  (should (eql (sequ-el--parse-param-value "-7") -7))
  (should (equal (sequ-el--parse-param-value "3.14") 3.14))
  (should (equal (sequ-el--parse-param-value "02138") "02138"))
  (should (equal (sequ-el--parse-param-value "2026-12-01") "2026-12-01")))

(ert-deftest sequ-el-test-bind-params-memory-execute-and-export ()
  "Minibuffer prompting memorizes per-buffer values and binds across execute and export."
  (let* ((tmp-csv (make-temp-file "sequ-el-param-" nil ".csv"))
         (sequ-el-connections '(("ert-bind" :dialect "sqlite" :params (:database ":memory:"))))
         (src-buf (generate-new-buffer " *sequ-el-bind-sql*"))
         (received-res nil)
         (sequ-el-results-display-function
          (lambda (res _meta) (setq received-res res)))
         (seen-defaults nil))
    (unwind-protect
        (progn
          (delete-file tmp-csv)
          (sequ-el-rpc-request-sync
           'connection/connect
           (sequ-el--build-connect-payload "ert-bind"))
          (with-current-buffer src-buf
            (sql-mode)
            (setq sequ-el-current-connection "ert-bind")
            (insert "SELECT :num + 1 AS next_num, @tag AS lbl;")
            (goto-char (point-min))

            ;; Run 1: user supplies values for :num and @tag
            (cl-letf (((symbol-function 'read-string)
                       (lambda (prompt &optional _init _hist default)
                         (push (cons prompt default) seen-defaults)
                         (if (string-search "num" prompt) "41" "etl_v1"))))
              (sequ-el-execute-at-point))
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (null received-res) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should received-res)
            (should (equal (plist-get received-res :rows) [[42 "etl_v1"]]))

            ;; Run 2: export reuses per-buffer memorized defaults ("41" and "etl_v1")
            (setq seen-defaults nil)
            (cl-letf (((symbol-function 'read-string)
                       (lambda (prompt &optional _init _hist default)
                         (push (cons prompt default) seen-defaults)
                         default)))
              (sequ-el-export "csv" "full" tmp-csv))
            (should (cl-some (lambda (p) (equal (cdr p) "41")) seen-defaults))
            (should (cl-some (lambda (p) (equal (cdr p) "etl_v1")) seen-defaults))
            (let ((deadline (+ (float-time) 5.0)))
              (while (and (or (not (file-exists-p tmp-csv))
                              (> (length (sequ-el-rpc-active-tasks)) 0))
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (with-temp-buffer
              (insert-file-contents tmp-csv)
              (should (string-match-p "42,etl_v1" (buffer-string))))))
      (sequ-el-rpc-stop-server)
      (when (file-exists-p tmp-csv) (delete-file tmp-csv))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

;;; M6.3 Interactive Task Drawer & Multi-Task Management Tests

(ert-deftest sequ-el-test-task-drawer-click-cancel-and-inspect ()
  "Task drawer (`SPC m T' / mode-line click) lists running & recent tasks with cancel/inspect."
  (should (eq (lookup-key sequ-el-localleader-map (kbd "T")) #'sequ-el-task-drawer))
  (should (eq (lookup-key sequ-el-status--mode-line-map [mode-line mouse-1])
              #'sequ-el-task-drawer))

  (let ((drawer-buf nil)
        (log-buf nil)
        (cancelled-ids nil))
    (unwind-protect
        (progn
          (sequ-el-status-reset)
          (setq sequ-el-status--recent nil)

          ;; Create 1 finished task + 1 running task
          (sequ-el-status-on-task-start
           (list :task-id "done-1" :conn-id "local" :kind "execute"
                 :sql "SELECT 1 AS a"))
          (sequ-el-status-on-task-finish "done-1" 'success (list :row_count 10))

          (sequ-el-status-on-task-start
           (list :task-id "run-2" :conn-id "prod-pg" :kind "export"
                 :sql "SELECT * FROM big_events"))

          ;; Mode-line badge carries clickable local-map
          (let* ((ml (sequ-el-status-mode-line-string))
                 (lmap (get-text-property 0 'local-map ml)))
            (should (keymapp lmap))
            (should (eq (lookup-key lmap [mode-line mouse-1]) #'sequ-el-task-drawer)))

          ;; Open task drawer and verify sections & actions
          (setq drawer-buf (sequ-el-task-drawer t))
          (with-current-buffer drawer-buf
            (should (derived-mode-p 'sequ-el-tasks-mode))
            (should buffer-read-only)
            (let ((txt (buffer-string)))
              (should (string-match-p "Running (1)" txt))
              (should (string-match-p "Recent (1)" txt))
              (should (string-match-p "run-2" txt))
              (should (string-match-p "prod-pg" txt))
              (should (string-match-p "done-1" txt))
              (should (string-match-p "10 rows" txt)))

            ;; Move to running task `run-2': inspect log (`RET') and cancel (`k')
            (goto-char (point-min))
            (search-forward "run-2")
            (setq log-buf (sequ-el-tasks-inspect-at-point t))
            (with-current-buffer log-buf
              (let ((ltxt (buffer-string)))
                (should (string-match-p "Task ID:[ \t]+run-2" ltxt))
                (should (string-match-p "Connection:[ \t]+prod-pg" ltxt))
                (should (string-match-p "SELECT \\* FROM big_events" ltxt))))

            (cl-letf (((symbol-function 'sequ-el-rpc-cancel)
                       (lambda (tid &rest _args) (push tid cancelled-ids))))
              (sequ-el-tasks-cancel-at-point))
            (should (equal cancelled-ids '("run-2")))
            (should (equal (plist-get (sequ-el-status-get-task "run-2") :phase)
                           "cancelling"))

            ;; Clear recent tasks (`c')
            (sequ-el-tasks-clear-recent)
            (should (null sequ-el-status--recent))))
      (sequ-el-status-reset)
      (setq sequ-el-status--recent nil)
      (dolist (b (list log-buf drawer-buf))
        (when (buffer-live-p b) (kill-buffer b))))))

(provide 'sequ-el-tests)
;;; sequ-el-tests.el ends here
