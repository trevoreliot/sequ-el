;;; sequ-el-rpc.el --- JSON-RPC 2.0 client and daemon lifecycle for sequ-el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Thin Elisp JSON-RPC 2.0 client wrapping built-in `jsonrpc-process-connection'
;; to communicate with the persistent Python `sequ_el_server' subprocess over
;; stdin/stdout using LSP Content-Length framing.

;;; Code:

(require 'cl-lib)
(require 'jsonrpc)

(defgroup sequ-el-rpc nil
  "JSON-RPC backend settings for sequ-el."
  :group 'sequ-el
  :prefix "sequ-el-")

(defconst sequ-el-rpc--source-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory containing `sequ-el-rpc.el'.")

(defcustom sequ-el-uv-executable "uv"
  "Path or executable name for `uv'."
  :type 'string
  :group 'sequ-el-rpc)

(defcustom sequ-el-backend-directory
  (expand-file-name "../backend" sequ-el-rpc--source-dir)
  "Path to the `sequ-el' Python backend directory containing pyproject.toml."
  :type 'directory
  :group 'sequ-el-rpc)

(defcustom sequ-el-server-command nil
  "Optional explicit command list to launch `sequ_el_server'.
When nil, defaults to:
  (sequ-el-uv-executable \"run\" \"--directory\" sequ-el-backend-directory
   \"python\" \"-m\" \"sequ_el_server\")."
  :type '(choice (const :tag "Default uv command" nil)
                 (repeat string))
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-timeout 300
  "Default timeout in seconds for JSON-RPC requests."
  :type 'integer
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-events-buffer-size 2000000
  "Maximum size in bytes for the JSON-RPC events log buffer (0 disables)."
  :type '(choice (const :tag "Unlimited" nil) integer)
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-progress-hook nil
  "Hook run with one argument (PARAMS plist) on `task/progress' notifications."
  :type 'hook
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-connection-status-hook nil
  "Hook run with one argument (PARAMS plist) on `connection/status' notifications."
  :type 'hook
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-task-start-hook nil
  "Hook run with one argument (TASK-META plist) when a tracked RPC task starts."
  :type 'hook
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-task-finish-hook nil
  "Hook run with (TASK-ID STATUS INFO) when a tracked RPC task finishes.
STATUS is one of `success', `cancelled', or `error'."
  :type 'hook
  :group 'sequ-el-rpc)

(defcustom sequ-el-rpc-shutdown-hook nil
  "Hook run with no arguments when the backend RPC server stops."
  :type 'hook
  :group 'sequ-el-rpc)

(defvar sequ-el-rpc--connection nil
  "Active singleton `jsonrpc-process-connection' to `sequ_el_server'.")

(defvar sequ-el-rpc--stderr-buffer-name "*sequ-el-server-stderr*"
  "Name of the buffer capturing `sequ_el_server' stderr output.")

(defvar sequ-el-rpc--task-counter 0
  "Monotonic counter for generating unique client-side task IDs.")

(defvar sequ-el-rpc--active-tasks (make-hash-table :test #'equal)
  "Map from `task_id' string to active task metadata plist.")

(defvar sequ-el-rpc--connection-states (make-hash-table :test #'equal)
  "Map from `conn_id' string to latest status plist (:state :detail).")

(defun sequ-el-rpc--build-command ()
  "Return the command list used to launch `sequ_el_server'."
  (or sequ-el-server-command
      (list sequ-el-uv-executable
            "run"
            "--directory" (expand-file-name sequ-el-backend-directory)
            "python" "-m" "sequ_el_server")))

(defun sequ-el-rpc-next-task-id (&optional prefix)
  "Generate a unique task ID string with optional PREFIX (default \"task\")."
  (cl-incf sequ-el-rpc--task-counter)
  (format "%s-%d" (or prefix "task") sequ-el-rpc--task-counter))

(defun sequ-el-rpc-active-tasks ()
  "Return a list of metadata plists for all currently active RPC tasks."
  (let (tasks)
    (maphash (lambda (_id info) (push info tasks)) sequ-el-rpc--active-tasks)
    (nreverse tasks)))

(defun sequ-el-rpc-connection-state (conn-id)
  "Return the latest connection status plist for CONN-ID, or nil."
  (gethash conn-id sequ-el-rpc--connection-states))

(defun sequ-el-rpc--handle-notification (_conn method params)
  "Dispatch incoming JSON-RPC notifications from `sequ_el_server'.
METHOD is a symbol and PARAMS is a plist."
  (pcase method
    ('task/progress
     (let* ((task-id (plist-get params :task_id))
            (existing (and task-id (gethash task-id sequ-el-rpc--active-tasks))))
       (when existing
         (setq existing (plist-put existing :phase (plist-get params :phase)))
         (setq existing (plist-put existing :detail (plist-get params :detail)))
         (setq existing (plist-put existing :elapsed-ms (plist-get params :elapsed_ms)))
         (puthash task-id existing sequ-el-rpc--active-tasks))
       (run-hook-with-args 'sequ-el-rpc-progress-hook params)))
    ('connection/status
     (let ((conn-id (plist-get params :conn_id)))
       (when conn-id
         (puthash conn-id
                  (list :state (plist-get params :state)
                        :detail (plist-get params :detail))
                  sequ-el-rpc--connection-states))
       (run-hook-with-args 'sequ-el-rpc-connection-status-hook params)))
    (_ nil)))

(defun sequ-el-rpc--on-shutdown (conn)
  "Clean up state when the backend JSON-RPC process CONN shuts down."
  (when (eq conn sequ-el-rpc--connection)
    (setq sequ-el-rpc--connection nil)
    (clrhash sequ-el-rpc--active-tasks)
    (clrhash sequ-el-rpc--connection-states)
    (run-hooks 'sequ-el-rpc-shutdown-hook)))

(defun sequ-el-rpc-running-p ()
  "Return non-nil if the persistent backend RPC server is running."
  (and sequ-el-rpc--connection
       (jsonrpc-running-p sequ-el-rpc--connection)))

(defun sequ-el-rpc-ensure-server ()
  "Return the active `jsonrpc-process-connection', starting the backend if needed."
  (if (sequ-el-rpc-running-p)
      sequ-el-rpc--connection
    (let* ((cmd (sequ-el-rpc--build-command))
           (stderr-buf (get-buffer-create sequ-el-rpc--stderr-buffer-name))
           (proc (make-process
                  :name "sequ-el-server"
                  :command cmd
                  :connection-type 'pipe
                  :coding 'no-conversion
                  :stderr stderr-buf
                  :noquery t))
           (conn (make-instance
                  'jsonrpc-process-connection
                  :name "sequ-el"
                  :process proc
                  :notification-dispatcher #'sequ-el-rpc--handle-notification
                  :on-shutdown #'sequ-el-rpc--on-shutdown
                  :events-buffer-config
                  (list :size sequ-el-rpc-events-buffer-size
                        :format 'short))))
      (setq sequ-el-rpc--connection conn)
      conn)))

(defun sequ-el-rpc-stop-server ()
  "Stop the persistent `sequ_el_server' subprocess if running."
  (interactive)
  (when sequ-el-rpc--connection
    (let* ((conn sequ-el-rpc--connection)
           (proc (ignore-errors (jsonrpc--process conn))))
      (setq sequ-el-rpc--connection nil)
      (clrhash sequ-el-rpc--active-tasks)
      (clrhash sequ-el-rpc--connection-states)
      (when (and proc (process-live-p proc))
        (ignore-errors (process-send-eof proc)))
      (ignore-errors (jsonrpc-shutdown conn))
      (run-hooks 'sequ-el-rpc-shutdown-hook))))

(defun sequ-el-rpc--register-task (task-meta)
  "Register TASK-META plist in `sequ-el-rpc--active-tasks' if it has `:task-id'."
  (let ((task-id (plist-get task-meta :task-id)))
    (when task-id
      (let ((entry (append (list :started-at (float-time)) task-meta)))
        (puthash task-id entry sequ-el-rpc--active-tasks)
        (run-hook-with-args 'sequ-el-rpc-task-start-hook entry)))))

(defun sequ-el-rpc--unregister-task (task-id &optional status info)
  "Remove TASK-ID from `sequ-el-rpc--active-tasks' and run finish hook."
  (when task-id
    (remhash task-id sequ-el-rpc--active-tasks)
    (when status
      (run-hook-with-args 'sequ-el-rpc-task-finish-hook task-id status info))))

(cl-defun sequ-el-rpc-request-async (method params &key success-fn error-fn timeout-fn
                                            (timeout sequ-el-rpc-timeout) task-meta)
  "Send an asynchronous JSON-RPC request for METHOD with PARAMS.
Optional callbacks SUCCESS-FN, ERROR-FN, and TIMEOUT-FN are invoked upon
completion.  If TASK-META contains `:task-id', the task is tracked in
`sequ-el-rpc--active-tasks' for the lifetime of the request."
  (let ((conn (sequ-el-rpc-ensure-server))
        (task-id (plist-get task-meta :task-id)))
    (when task-meta
      (sequ-el-rpc--register-task task-meta))
    (jsonrpc-async-request
     conn method params
     :timeout timeout
     :success-fn (lambda (result)
                   (sequ-el-rpc--unregister-task task-id 'success result)
                   (when success-fn
                     (funcall success-fn result)))
     :error-fn (lambda (err)
                 (let ((status (if (eql (plist-get err :code) -32004)
                                   'cancelled
                                 'error)))
                   (sequ-el-rpc--unregister-task task-id status err))
                 (when error-fn
                   (funcall error-fn err)))
     :timeout-fn (lambda ()
                   (let ((err (list :code -32000 :message "RPC request timed out")))
                     (sequ-el-rpc--unregister-task task-id 'error err)
                     (if timeout-fn
                         (funcall timeout-fn)
                       (when error-fn
                         (funcall error-fn err))))))))

(defun sequ-el-rpc-request-sync (method params &optional timeout)
  "Send a synchronous JSON-RPC request for METHOD with PARAMS.
Optional TIMEOUT overrides `sequ-el-rpc-timeout'."
  (let ((conn (sequ-el-rpc-ensure-server)))
    (jsonrpc-request conn method params :timeout (or timeout sequ-el-rpc-timeout))))

(cl-defun sequ-el-rpc-connect (payload &key success-fn error-fn)
  "Send `connection/connect' with PAYLOAD asynchronously."
  (sequ-el-rpc-request-async
   'connection/connect payload
   :success-fn success-fn
   :error-fn error-fn))

(cl-defun sequ-el-rpc-disconnect (conn-id &key success-fn error-fn)
  "Send `connection/disconnect' for CONN-ID asynchronously."
  (sequ-el-rpc-request-async
   'connection/disconnect (list :conn_id conn-id)
   :success-fn success-fn
   :error-fn error-fn))

(cl-defun sequ-el-rpc-execute (conn-id sql &key task-id (limit 500) (max-cell-chars 4096)
                                       params buffer success-fn error-fn)
  "Send `query/execute' for CONN-ID and SQL asynchronously.
Returns the `task_id' string assigned to this execution."
  (let* ((tid (or task-id (sequ-el-rpc-next-task-id "exec")))
         (payload (list :task_id tid
                        :conn_id conn-id
                        :sql sql
                        :limit limit
                        :max_cell_chars max-cell-chars
                        :params params)))
    (sequ-el-rpc-request-async
     'query/execute payload
     :task-meta (list :task-id tid
                      :conn-id conn-id
                      :kind "execute"
                      :buffer buffer
                      :sql sql)
     :success-fn success-fn
     :error-fn error-fn)
    tid))

(cl-defun sequ-el-rpc-cancel (task-id &key success-fn error-fn)
  "Send `task/cancel' for TASK-ID asynchronously."
  (sequ-el-rpc-request-async
   'task/cancel (list :task_id task-id)
   :success-fn success-fn
   :error-fn error-fn))

(cl-defun sequ-el-rpc-schema-get (conn-id &key success-fn error-fn)
  "Send cache-only `schema/get' for CONN-ID asynchronously."
  (sequ-el-rpc-request-async
   'schema/get (list :conn_id conn-id)
   :success-fn success-fn
   :error-fn error-fn))

(cl-defun sequ-el-rpc-schema-refresh (conn-id &key task-id schemas buffer success-fn error-fn)
  "Send `schema/refresh' for CONN-ID asynchronously.
Returns the `task_id' assigned to this refresh."
  (let* ((tid (or task-id (sequ-el-rpc-next-task-id "schema")))
         (payload (list :task_id tid
                        :conn_id conn-id
                        :schemas (when schemas (vconcat schemas)))))
    (sequ-el-rpc-request-async
     'schema/refresh payload
     :task-meta (list :task-id tid
                      :conn-id conn-id
                      :kind "schema"
                      :buffer buffer)
     :success-fn success-fn
     :error-fn error-fn)
    tid))

(cl-defun sequ-el-rpc-export (conn-id sql path fmt &key task-id delimiter limit
                                      params buffer success-fn error-fn)
  "Send `query/export' for CONN-ID, SQL, PATH, and FMT asynchronously.
Returns the `task_id' assigned to this export."
  (let* ((tid (or task-id (sequ-el-rpc-next-task-id "export")))
         (payload (list :task_id tid
                        :conn_id conn-id
                        :sql sql
                        :path (expand-file-name path)
                        :format fmt
                        :delimiter delimiter
                        :limit limit
                        :params params)))
    (sequ-el-rpc-request-async
     'query/export payload
     :task-meta (list :task-id tid
                      :conn-id conn-id
                      :kind "export"
                      :buffer buffer
                      :sql sql)
     :success-fn success-fn
     :error-fn error-fn)
    tid))

(cl-defun sequ-el-rpc-explain (conn-id sql &key task-id analyze buffer success-fn error-fn)
  "Send `query/explain' for CONN-ID and SQL asynchronously.
Returns the `task_id' assigned to this explain request."
  (let* ((tid (or task-id (sequ-el-rpc-next-task-id "explain")))
         (payload (list :task_id tid
                        :conn_id conn-id
                        :sql sql
                        :analyze (if analyze t :json-false))))
    (sequ-el-rpc-request-async
     'query/explain payload
     :task-meta (list :task-id tid
                      :conn-id conn-id
                      :kind "explain"
                      :buffer buffer
                      :sql sql)
     :success-fn success-fn
     :error-fn error-fn)
    tid))

(provide 'sequ-el-rpc)
;;; sequ-el-rpc.el ends here
