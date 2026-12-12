;;; sequ-el-status.el --- Ghostel-style status indicator for sequ-el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Non-blocking Ghostel-style task status indicator for `sequ-el'.
;; Maintains an Elisp task registry updated via `task/progress' notifications,
;; animates a braille spinner + elapsed timer in `global-mode-string' strictly
;; while tasks are active, mirrors active query state into the results buffer
;; `header-line-format', and renders transient `✓' / `⊘ cancelled' and
;; persistent `✗' terminal states.

;;; Code:

(require 'cl-lib)
(require 'sequ-el-rpc)
(require 'sequ-el-results)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

(defgroup sequ-el-status nil
  "Visual status and spinner settings for sequ-el."
  :group 'sequ-el
  :prefix "sequ-el-status-")

(defcustom sequ-el-status-spinner-frames
  ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]
  "Vector of braille frames cycled while backend tasks are running."
  :type '(vector string)
  :group 'sequ-el-status)

(defcustom sequ-el-status-spinner-interval 0.1
  "Refresh interval in seconds for the active spinner timer."
  :type 'number
  :group 'sequ-el-status)

(defcustom sequ-el-status-success-duration 3.0
  "Seconds to keep transient `✓' and `⊘ cancelled' badges visible."
  :type 'number
  :group 'sequ-el-status)

(defcustom sequ-el-status-max-recent 20
  "Maximum number of completed task records retained in recent history."
  :type 'integer
  :group 'sequ-el-status)

(defcustom sequ-el-tasks-buffer-name "*sequ-el tasks*"
  "Name of the interactive task drawer buffer (`SPC m T')."
  :type 'string
  :group 'sequ-el-status)

(defcustom sequ-el-task-log-buffer-name "*sequ-el task log*"
  "Name of the task detail/log inspection buffer."
  :type 'string
  :group 'sequ-el-status)

;;; Faces

(defface sequ-el-status-running-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for the active spinner and elapsed timer."
  :group 'sequ-el-status)

(defface sequ-el-status-success-face
  '((t :inherit success :weight bold))
  "Face for transient `✓' success state."
  :group 'sequ-el-status)

(defface sequ-el-status-error-face
  '((t :inherit error :weight bold))
  "Face for persistent `✗' failure state."
  :group 'sequ-el-status)

(defface sequ-el-status-cancelled-face
  '((t :inherit warning :weight bold))
  "Face for transient `⊘ cancelled' state."
  :group 'sequ-el-status)

;;; Internal State

(defvar sequ-el-status--tasks (make-hash-table :test #'equal)
  "Hash table mapping active `task_id' strings to task status plists.")

(defvar sequ-el-status--recent nil
  "List of recent finished task plists (newest first).")

(defvar sequ-el-status--frame-index 0
  "Current frame index into `sequ-el-status-spinner-frames'.")

(defvar sequ-el-status--spinner-timer nil
  "Repeating timer animating the spinner while tasks are active.")

(defvar sequ-el-status--clear-timer nil
  "One-shot timer clearing transient success/cancelled status badges.")

(defvar sequ-el-status--terminal nil
  "Plist describing the latest terminal badge (:state :text :tooltip :res-buf).")

(defvar sequ-el-status--reauth-conn nil
  "Connection ID currently reauthenticating, or nil.")

(defvar sequ-el-status--mirrored-buffers nil
  "List of results buffers currently displaying a mirrored status prefix.")

(defconst sequ-el-status--mode-line-item
  '(:eval (sequ-el-status-mode-line-string))
  "Element installed in `global-mode-string'.")

(defvar sequ-el-status--mode-line-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'sequ-el-task-drawer)
    map)
  "Keymap attached to the mode-line badge to open the task drawer on click.")

;;; Helpers

(defun sequ-el-status--escape-mode-line (str)
  "Escape `%' in STR so mode-line formatting never interprets it."
  (if (string-search "%" str)
      (string-replace "%" "%%" str)
    str))

(defun sequ-el-status--format-elapsed (seconds)
  "Format elapsed SECONDS as a compact timer string (e.g. \"1.2s\", \"1m05s\")."
  (let ((secs (max 0.0 (float seconds))))
    (if (< secs 60.0)
        (format "%.1fs" secs)
      (let ((mins (floor (/ secs 60.0)))
            (rem (floor (mod secs 60.0))))
        (format "%dm%02ds" mins rem)))))

(defun sequ-el-status--current-frame ()
  "Return the current spinner glyph string."
  (aref sequ-el-status-spinner-frames
        (mod sequ-el-status--frame-index (length sequ-el-status-spinner-frames))))

(defun sequ-el-status--resolve-results-buffer (source-buffer)
  "Return live results buffer associated with SOURCE-BUFFER, or nil."
  (when (buffer-live-p source-buffer)
    (with-current-buffer source-buffer
      (cond
       ((derived-mode-p 'sequ-el-results-mode) source-buffer)
       ((buffer-live-p sequ-el--results-buffer) sequ-el--results-buffer)
       (t nil)))))

(defun sequ-el-status--running-tasks ()
  "Return a list of all active task plists sorted oldest-first."
  (let (items)
    (maphash (lambda (_id task) (push task items)) sequ-el-status--tasks)
    (sort items (lambda (a b)
                  (< (or (plist-get a :started-at) 0.0)
                     (or (plist-get b :started-at) 0.0))))))

(defun sequ-el-status--cancel-clear-timer ()
  "Cancel any pending transient badge auto-clear timer."
  (when (timerp sequ-el-status--clear-timer)
    (cancel-timer sequ-el-status--clear-timer))
  (setq sequ-el-status--clear-timer nil))

(defun sequ-el-status--stop-spinner ()
  "Stop the spinner animation timer if running."
  (when (timerp sequ-el-status--spinner-timer)
    (cancel-timer sequ-el-status--spinner-timer))
  (setq sequ-el-status--spinner-timer nil
        sequ-el-status--frame-index 0))

(defun sequ-el-status--ensure-spinner ()
  "Start the spinner animation timer if not already active."
  (unless (timerp sequ-el-status--spinner-timer)
    (setq sequ-el-status--frame-index 0
          sequ-el-status--spinner-timer
          (run-at-time sequ-el-status-spinner-interval
                       sequ-el-status-spinner-interval
                       #'sequ-el-status--tick))))

(defun sequ-el-status--clear-mirrored-buffers ()
  "Clear `sequ-el-results--status-prefix' in all previously mirrored buffers."
  (dolist (buf sequ-el-status--mirrored-buffers)
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq sequ-el-results--status-prefix nil))))
  (setq sequ-el-status--mirrored-buffers nil))

(defun sequ-el-status--sync-results-buffers ()
  "Mirror active spinner or terminal status into associated results buffers."
  (sequ-el-status--clear-mirrored-buffers)
  (let ((running (sequ-el-status--running-tasks))
        (frame (sequ-el-status--current-frame))
        (now (float-time)))
    (if running
        (dolist (task running)
          (let ((res-buf (sequ-el-status--resolve-results-buffer
                          (plist-get task :buffer))))
            (when (buffer-live-p res-buf)
              (let* ((phase (or (plist-get task :phase) "running"))
                     (elapsed (sequ-el-status--format-elapsed
                               (- now (or (plist-get task :started-at) now))))
                     (prefix (propertize (format "%s %s %s" frame phase elapsed)
                                         'face 'sequ-el-status-running-face)))
                (with-current-buffer res-buf
                  (setq sequ-el-results--status-prefix prefix))
                (cl-pushnew res-buf sequ-el-status--mirrored-buffers)))))
      (when sequ-el-status--terminal
        (let ((res-buf (plist-get sequ-el-status--terminal :res-buf))
              (text (plist-get sequ-el-status--terminal :text)))
          (when (and (buffer-live-p res-buf) text)
            (with-current-buffer res-buf
              (setq sequ-el-results--status-prefix text))
            (cl-pushnew res-buf sequ-el-status--mirrored-buffers)))))))

(defun sequ-el-status--tick ()
  "Advance spinner animation frame and refresh mode-line and header-lines."
  (if (= (hash-table-count sequ-el-status--tasks) 0)
      (sequ-el-status--stop-spinner)
    (setq sequ-el-status--frame-index
          (mod (1+ sequ-el-status--frame-index)
               (length sequ-el-status-spinner-frames)))
    (sequ-el-status--sync-results-buffers)
    (sequ-el-tasks--refresh-if-live)
    (force-mode-line-update t)))

(defun sequ-el-status--schedule-clear ()
  "Schedule auto-clearing of transient terminal status badges."
  (sequ-el-status--cancel-clear-timer)
  (when (> sequ-el-status-success-duration 0)
    (setq sequ-el-status--clear-timer
          (run-at-time sequ-el-status-success-duration nil
                       #'sequ-el-status--clear-transient))))

(defun sequ-el-status--clear-transient ()
  "Clear transient success/cancelled state if no new tasks are running."
  (setq sequ-el-status--clear-timer nil)
  (when (and (= (hash-table-count sequ-el-status--tasks) 0)
             sequ-el-status--terminal
             (memq (plist-get sequ-el-status--terminal :state)
                   '(success cancelled)))
    (setq sequ-el-status--terminal nil)
    (sequ-el-status--clear-mirrored-buffers)
    (force-mode-line-update t)))

(defun sequ-el-status--record-recent (task)
  "Push finished TASK onto `sequ-el-status--recent', capping its length."
  (push task sequ-el-status--recent)
  (when (> (length sequ-el-status--recent) sequ-el-status-max-recent)
    (setcdr (nthcdr (1- sequ-el-status-max-recent) sequ-el-status--recent) nil)))

;;; Public Task Registry API

(defun sequ-el-status-get-task (task-id)
  "Return the active task plist for TASK-ID, or nil."
  (gethash task-id sequ-el-status--tasks))

(defun sequ-el-status-active-tasks ()
  "Return a list of all currently tracked running task plists."
  (sequ-el-status--running-tasks))

(defun sequ-el-status-all-tasks ()
  "Return running tasks followed by recent completed tasks."
  (append (sequ-el-status--running-tasks) sequ-el-status--recent))

(defun sequ-el-status-on-task-start (task-meta)
  "Register a newly started task from TASK-META plist and start spinner."
  (let ((task-id (plist-get task-meta :task-id)))
    (when task-id
      (sequ-el-status--cancel-clear-timer)
      (setq sequ-el-status--terminal nil)
      (puthash task-id
               (list :task-id task-id
                     :conn-id (plist-get task-meta :conn-id)
                     :kind (or (plist-get task-meta :kind) "execute")
                     :phase (or (plist-get task-meta :phase) "executing")
                     :detail (or (plist-get task-meta :detail) "")
                     :sql (plist-get task-meta :sql)
                     :state 'running
                     :started-at (or (plist-get task-meta :started-at) (float-time))
                     :elapsed-ms 0
                     :buffer (plist-get task-meta :buffer))
               sequ-el-status--tasks)
      (sequ-el-status--ensure-spinner)
      (sequ-el-status--sync-results-buffers)
      (sequ-el-tasks--refresh-if-live)
      (force-mode-line-update t))))

(defun sequ-el-status-on-progress (params)
  "Update task registry from a backend `task/progress' PARAMS plist."
  (let ((task-id (plist-get params :task_id)))
    (when task-id
      (let ((task (gethash task-id sequ-el-status--tasks)))
        (unless task
          (setq task (list :task-id task-id
                           :conn-id (plist-get params :conn_id)
                           :kind (or (plist-get params :kind) "execute")
                           :state 'running
                           :started-at (float-time)))
          (sequ-el-status--cancel-clear-timer)
          (setq sequ-el-status--terminal nil))
        (setq task (plist-put task :phase (or (plist-get params :phase) "running")))
        (setq task (plist-put task :detail (or (plist-get params :detail) "")))
        (setq task (plist-put task :elapsed-ms (or (plist-get params :elapsed_ms) 0)))
        (puthash task-id task sequ-el-status--tasks)
        (sequ-el-status--ensure-spinner)
        (sequ-el-status--sync-results-buffers)
        (sequ-el-tasks--refresh-if-live)
        (force-mode-line-update t)))))

(defun sequ-el-status-mark-cancelling (task-id)
  "Mark TASK-ID as cancelling immediately when the user requests cancel."
  (when-let* ((task (gethash task-id sequ-el-status--tasks)))
    (setq task (plist-put task :phase "cancelling"))
    (puthash task-id task sequ-el-status--tasks)
    (sequ-el-status--sync-results-buffers)
    (sequ-el-tasks--refresh-if-live)
    (force-mode-line-update t)))

(defun sequ-el-status-on-task-finish (task-id status &optional info)
  "Finalize TASK-ID with terminal STATUS (`success', `cancelled', or `error').
INFO is the optional JSON-RPC result or error plist."
  (let* ((task (gethash task-id sequ-el-status--tasks))
         (now (float-time))
         (started (or (plist-get task :started-at) now))
         (elapsed-secs (max 0.0 (- now started)))
         (elapsed-str (sequ-el-status--format-elapsed elapsed-secs))
         (src-buf (plist-get task :buffer))
         (res-buf (sequ-el-status--resolve-results-buffer src-buf))
         (summary (pcase status
                    ('success
                     (let ((rc (and (listp info) (plist-get info :row_count))))
                       (if rc (format "%d rows" rc) "ok")))
                    ('cancelled "cancelled")
                    (_ (or (and (listp info) (plist-get info :message))
                           "error")))))
    (remhash task-id sequ-el-status--tasks)
    (when task
      (setq task (plist-put task :state status))
      (setq task (plist-put task :ended-at now))
      (setq task (plist-put task :summary summary))
      (setq task (plist-put task :info info))
      (sequ-el-status--record-recent task))
    (when (= (hash-table-count sequ-el-status--tasks) 0)
      (sequ-el-status--stop-spinner)
      (pcase status
        ('success
         (let* ((row-count (and (listp info) (plist-get info :row_count)))
                (label (if row-count
                           (format "✓ %d rows (%s)" row-count elapsed-str)
                         (format "✓ %s" elapsed-str)))
                (badge (propertize label 'face 'sequ-el-status-success-face)))
           (setq sequ-el-status--terminal
                 (list :state 'success
                       :text badge
                       :tooltip (format "sequ-el: finished in %s (click for task drawer)"
                                        elapsed-str)
                       :res-buf res-buf))
           (sequ-el-status--schedule-clear)))
        ('cancelled
         (let ((badge (propertize "⊘ cancelled" 'face 'sequ-el-status-cancelled-face)))
           (setq sequ-el-status--terminal
                 (list :state 'cancelled
                       :text badge
                       :tooltip (format "sequ-el: task %s cancelled (click for task drawer)"
                                        task-id)
                       :res-buf res-buf))
           (sequ-el-status--schedule-clear)))
        (_
         (let* ((err-msg (or (and (listp info) (plist-get info :message))
                             "Query failed"))
                (badge (propertize "✗ error" 'face 'sequ-el-status-error-face)))
           (sequ-el-status--cancel-clear-timer)
           (setq sequ-el-status--terminal
                 (list :state 'error
                       :text badge
                       :tooltip (format "sequ-el error: %s (click or SPC m T for task drawer)"
                                        err-msg)
                       :res-buf res-buf))))))
    (sequ-el-status--sync-results-buffers)
    (sequ-el-tasks--refresh-if-live)
    (force-mode-line-update t)))

(defun sequ-el-status-clear ()
  "Clear any persistent `✗' or transient status indicator."
  (interactive)
  (sequ-el-status--cancel-clear-timer)
  (setq sequ-el-status--terminal nil)
  (sequ-el-status--sync-results-buffers)
  (force-mode-line-update t))

(defun sequ-el-status-on-connection-status (params)
  "Handle `connection/status' notification PARAMS (e.g. reauthenticating)."
  (let ((conn-id (plist-get params :conn_id))
        (state (plist-get params :state))
        (detail (or (plist-get params :detail) "")))
    (cond
     ((equal state "reauthenticating")
      (setq sequ-el-status--reauth-conn conn-id)
      (message "sequ-el [%s]: reauthenticating (%s)" (or conn-id "?") detail)
      (force-mode-line-update t))
     ((and (equal state "connected") (equal conn-id sequ-el-status--reauth-conn))
      (setq sequ-el-status--reauth-conn nil)
      (message "sequ-el [%s]: reauthenticated" conn-id)
      (force-mode-line-update t))
     ((and (equal state "error") (equal conn-id sequ-el-status--reauth-conn))
      (setq sequ-el-status--reauth-conn nil)
      (force-mode-line-update t)))))

(defun sequ-el-status-reset ()
  "Reset all tracked tasks, stop timers, and clear status indicators."
  (sequ-el-status--stop-spinner)
  (sequ-el-status--cancel-clear-timer)
  (clrhash sequ-el-status--tasks)
  (setq sequ-el-status--terminal nil
        sequ-el-status--reauth-conn nil)
  (sequ-el-status--clear-mirrored-buffers)
  (force-mode-line-update t))

;;; Mode-Line Rendering

(defun sequ-el-status-mode-line-string ()
  "Return the formatted `global-mode-string' indicator for `sequ-el'.
Returns an empty string when idle with no terminal badge."
  (let ((running (sequ-el-status--running-tasks)))
    (cond
     (running
      (let* ((count (length running))
             (primary (car running))
             (frame (sequ-el-status--current-frame))
             (now (float-time))
             (elapsed (sequ-el-status--format-elapsed
                       (- now (or (plist-get primary :started-at) now))))
             (phase (or (plist-get primary :phase) "running"))
             (detail (or (plist-get primary :detail) ""))
             (label (if (and (equal phase "exporting")
                             (not (string-empty-p detail)))
                        (format "%s (%s)" phase detail)
                      phase))
             (conn-id (plist-get primary :conn-id))
             (text (if (= count 1)
                       (format " %s %s %s" frame label elapsed)
                     (format " %s %d tasks %s" frame count elapsed)))
             (tooltip (format "sequ-el [%s]: %s (%s) — click or SPC m T for tasks | SPC m k to cancel"
                              (or conn-id "?") phase elapsed)))
        (propertize (sequ-el-status--escape-mode-line text)
                    'face 'sequ-el-status-running-face
                    'mouse-face 'mode-line-highlight
                    'local-map sequ-el-status--mode-line-map
                    'help-echo tooltip)))
     (sequ-el-status--reauth-conn
      (propertize
       (sequ-el-status--escape-mode-line
        (format " ⟳ reauthenticating [%s]" sequ-el-status--reauth-conn))
       'face 'sequ-el-status-running-face
       'mouse-face 'mode-line-highlight
       'local-map sequ-el-status--mode-line-map
       'help-echo (format "sequ-el: refreshing token for %s" sequ-el-status--reauth-conn)))
     (sequ-el-status--terminal
      (let ((text (plist-get sequ-el-status--terminal :text))
            (tooltip (plist-get sequ-el-status--terminal :tooltip)))
        (propertize (concat " " (sequ-el-status--escape-mode-line text))
                    'mouse-face 'mode-line-highlight
                    'local-map sequ-el-status--mode-line-map
                    'help-echo tooltip)))
     (t ""))))

;;; Interactive Task Drawer & Multi-Task Management (`SPC m T' / mode-line click)

(defun sequ-el-tasks--task-elapsed (task now)
  "Return formatted elapsed string for running or finished TASK at NOW."
  (let* ((started (or (plist-get task :started-at) now))
         (ended (or (plist-get task :ended-at) now)))
    (sequ-el-status--format-elapsed (max 0.0 (- ended started)))))

(defun sequ-el-tasks--state-badge (task)
  "Return propertized status badge string for TASK."
  (pcase (plist-get task :state)
    ('running
     (propertize (format "%s %s"
                         (sequ-el-status--current-frame)
                         (or (plist-get task :phase) "running"))
                 'face 'sequ-el-status-running-face))
    ('success
     (propertize "✓ done" 'face 'sequ-el-status-success-face))
    ('cancelled
     (propertize "⊘ cancelled" 'face 'sequ-el-status-cancelled-face))
    (_
     (propertize "✗ error" 'face 'sequ-el-status-error-face))))

(defun sequ-el-tasks--task-at-point (&optional pos)
  "Return task plist associated with the drawer line at POS, or nil."
  (save-excursion
    (goto-char (or pos (point)))
    (get-text-property (line-beginning-position) 'sequ-el-task)))

(defun sequ-el-tasks--render ()
  "Render running and recent tasks into `*sequ-el tasks*'."
  (let* ((target-id (plist-get (sequ-el-tasks--task-at-point) :task-id))
         (running (sequ-el-status--running-tasks))
         (recent sequ-el-status--recent)
         (now (float-time))
         (inhibit-read-only t))
    (erase-buffer)
    (setq-local header-line-format
                (propertize
                 (format " sequ-el Tasks (%d running, %d recent)  [k: cancel | K: cancel all | RET: inspect | l: server log | c: clear | q: close]"
                         (length running) (length recent))
                 'face 'sequ-el-results-status-face))
    (cl-flet ((insert-task-line (task)
                (let* ((start (point))
                       (tid (or (plist-get task :task-id) "?"))
                       (kind (or (plist-get task :kind) "execute"))
                       (conn (or (plist-get task :conn-id) "?"))
                       (elapsed (sequ-el-tasks--task-elapsed task now))
                       (badge (sequ-el-tasks--state-badge task))
                       (detail (if (eq (plist-get task :state) 'running)
                                   (or (plist-get task :detail) "")
                                 (or (plist-get task :summary) ""))))
                  (insert (format "  %-14s %-9s %-14s %-8s %-16s %s\n"
                                  tid kind conn elapsed badge detail))
                  (put-text-property start (point) 'sequ-el-task task))))
      (insert (propertize (format "Running (%d)\n" (length running))
                          'face 'sequ-el-results-header-face))
      (if (null running)
          (insert (propertize "  (none)\n" 'face 'sequ-el-results-status-face))
        (dolist (task running)
          (insert-task-line task)))
      (insert "\n"
              (propertize (format "Recent (%d)\n" (length recent))
                          'face 'sequ-el-results-header-face))
      (if (null recent)
          (insert (propertize "  (none)\n" 'face 'sequ-el-results-status-face))
        (dolist (task recent)
          (insert-task-line task))))
    (goto-char (point-min))
    (when target-id
      (let ((found nil))
        (while (and (not found) (not (eobp)))
          (if (equal (plist-get (sequ-el-tasks--task-at-point) :task-id) target-id)
              (setq found t)
            (forward-line 1)))
        (unless found
          (goto-char (point-min)))))))

(defun sequ-el-tasks--refresh-if-live ()
  "Re-render `*sequ-el tasks*' if the drawer buffer is currently open."
  (when-let* ((buf (get-buffer sequ-el-tasks-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'sequ-el-tasks-mode)
          (sequ-el-tasks--render))))))

(defun sequ-el-tasks-inspect-task (task &optional no-pop)
  "Inspect details, SQL, and error/result log for TASK in `*sequ-el task log*'."
  (let* ((now (float-time))
         (buf (get-buffer-create sequ-el-task-log-buffer-name))
         (tid (or (plist-get task :task-id) "?"))
         (conn (or (plist-get task :conn-id) "?"))
         (kind (or (plist-get task :kind) "execute"))
         (state (plist-get task :state))
         (elapsed (sequ-el-tasks--task-elapsed task now))
         (phase (or (plist-get task :phase) ""))
         (detail (or (plist-get task :detail) ""))
         (summary (or (plist-get task :summary) ""))
         (sql (plist-get task :sql)))
    (with-current-buffer buf
      (special-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq-local header-line-format
                    (propertize (format " Task %s [%s]  [q: close]" tid conn)
                                'face 'sequ-el-results-status-face))
        (insert (format "Task ID:    %s\n" tid)
                (format "Connection: %s\n" conn)
                (format "Kind:       %s\n" kind)
                (format "State:      %s\n" state)
                (format "Elapsed:    %s\n" elapsed))
        (unless (string-empty-p phase)
          (insert (format "Phase:      %s\n" phase)))
        (unless (string-empty-p detail)
          (insert (format "Detail:     %s\n" detail)))
        (unless (string-empty-p summary)
          (insert (format "Summary:    %s\n" summary)))
        (when (and sql (not (string-empty-p sql)))
          (insert "\n"
                  (propertize "SQL:\n" 'face 'sequ-el-results-header-face)
                  sql "\n"))
        (goto-char (point-min))))
    (unless no-pop
      (display-buffer buf '((display-buffer-reuse-window display-buffer-below-selected)
                            (window-height . 0.3))))
    buf))

(defun sequ-el-tasks-cancel-at-point ()
  "Cancel the running task on the current drawer line (`k')."
  (interactive)
  (let ((task (sequ-el-tasks--task-at-point)))
    (unless task
      (user-error "No task on current line"))
    (unless (eq (plist-get task :state) 'running)
      (user-error "Task `%s' is not running" (plist-get task :task-id)))
    (let ((tid (plist-get task :task-id)))
      (sequ-el-status-mark-cancelling tid)
      (sequ-el-rpc-cancel
       tid
       :success-fn (lambda (_res)
                     (message "sequ-el: cancellation requested for %s" tid))
       :error-fn (lambda (err)
                   (message "sequ-el: failed to cancel %s: %s"
                            tid (or (plist-get err :message) err)))))))

(defun sequ-el-tasks-cancel-all ()
  "Cancel all currently running tasks (`K')."
  (interactive)
  (let ((running (sequ-el-status--running-tasks)))
    (if (null running)
        (message "sequ-el: no running tasks")
      (dolist (task running)
        (let ((tid (plist-get task :task-id)))
          (sequ-el-status-mark-cancelling tid)
          (sequ-el-rpc-cancel tid)))
      (message "sequ-el: cancellation requested for %d task(s)" (length running)))))

(defun sequ-el-tasks-inspect-at-point (&optional no-pop)
  "Inspect full details and SQL for the task at point (`RET')."
  (interactive)
  (let ((task (sequ-el-tasks--task-at-point)))
    (unless task
      (user-error "No task on current line"))
    (sequ-el-tasks-inspect-task task no-pop)))

(defun sequ-el-tasks-open-server-log ()
  "Display the backend `*sequ-el-server-stderr*' log buffer (`l')."
  (interactive)
  (let ((buf (get-buffer-create sequ-el-rpc--stderr-buffer-name)))
    (display-buffer buf)))

(defun sequ-el-tasks-clear-recent ()
  "Clear recent finished tasks and any persistent error indicator (`c')."
  (interactive)
  (setq sequ-el-status--recent nil)
  (sequ-el-status-clear)
  (sequ-el-tasks--refresh-if-live))

(defun sequ-el-tasks-refresh ()
  "Refresh the task drawer (`g')."
  (interactive)
  (sequ-el-tasks--render))

(defvar sequ-el-tasks-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "k") #'sequ-el-tasks-cancel-at-point)
    (define-key map (kbd "K") #'sequ-el-tasks-cancel-all)
    (define-key map (kbd "RET") #'sequ-el-tasks-inspect-at-point)
    (define-key map (kbd "l") #'sequ-el-tasks-open-server-log)
    (define-key map (kbd "c") #'sequ-el-tasks-clear-recent)
    (define-key map (kbd "g") #'sequ-el-tasks-refresh)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-tasks-mode'.")

(define-derived-mode sequ-el-tasks-mode special-mode "sequ-el-tasks"
  "Read-only interactive task drawer for running and recent `sequ-el' tasks."
  :group 'sequ-el-status
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (buffer-disable-undo))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'sequ-el-tasks-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal sequ-el-tasks-mode-map
      (kbd "k") #'sequ-el-tasks-cancel-at-point
      (kbd "K") #'sequ-el-tasks-cancel-all
      (kbd "RET") #'sequ-el-tasks-inspect-at-point
      (kbd "l") #'sequ-el-tasks-open-server-log
      (kbd "c") #'sequ-el-tasks-clear-recent
      (kbd "g") #'sequ-el-tasks-refresh
      (kbd "q") #'quit-window)))

;;;###autoload
(defun sequ-el-task-drawer (&optional no-pop)
  "Open the interactive `*sequ-el tasks*' drawer (`SPC m T' or mode-line click).
When NO-POP is non-nil, populate the buffer without displaying it."
  (interactive)
  (let ((buf (get-buffer-create sequ-el-tasks-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'sequ-el-tasks-mode)
        (sequ-el-tasks-mode))
      (sequ-el-tasks--render))
    (unless no-pop
      (let ((win (display-buffer buf '((display-buffer-reuse-window
                                        display-buffer-at-bottom)
                                       (window-height . 0.25)))))
        (when win
          (select-window win))))
    buf))

;;;###autoload
(defun sequ-el-task-select ()
  "Pick a running or recent task via `completing-read' to cancel or inspect."
  (interactive)
  (let ((tasks (sequ-el-status-all-tasks)))
    (unless tasks
      (user-error "No running or recent sequ-el tasks"))
    (let* ((now (float-time))
           (alist (mapcar
                   (lambda (task)
                     (let* ((tid (plist-get task :task-id))
                            (conn (or (plist-get task :conn-id) "?"))
                            (kind (or (plist-get task :kind) "execute"))
                            (state (plist-get task :state))
                            (elapsed (sequ-el-tasks--task-elapsed task now))
                            (label (format "%s [%s] %s (%s, %s)"
                                           tid conn kind state elapsed)))
                       (cons label task)))
                   tasks))
           (chosen (completing-read "sequ-el task: " (mapcar #'car alist) nil t))
           (task (cdr (assoc chosen alist))))
      (when task
        (if (eq (plist-get task :state) 'running)
            (let ((tid (plist-get task :task-id)))
              (if (yes-or-no-p (format "Cancel running task %s? " tid))
                  (progn
                    (sequ-el-status-mark-cancelling tid)
                    (sequ-el-rpc-cancel tid))
                (sequ-el-tasks-inspect-task task)))
          (sequ-el-tasks-inspect-task task))))))

;;; Setup & Hook Installation

(defun sequ-el-status-install ()
  "Install `sequ-el-status' into `global-mode-string' and RPC hooks."
  (unless (boundp 'global-mode-string)
    (setq global-mode-string nil))
  (unless (member sequ-el-status--mode-line-item global-mode-string)
    (setq global-mode-string
          (append global-mode-string (list sequ-el-status--mode-line-item))))
  (add-hook 'sequ-el-rpc-task-start-hook #'sequ-el-status-on-task-start)
  (add-hook 'sequ-el-rpc-progress-hook #'sequ-el-status-on-progress)
  (add-hook 'sequ-el-rpc-task-finish-hook #'sequ-el-status-on-task-finish)
  (add-hook 'sequ-el-rpc-connection-status-hook #'sequ-el-status-on-connection-status)
  (add-hook 'sequ-el-rpc-shutdown-hook #'sequ-el-status-reset))

(sequ-el-status-install)

(provide 'sequ-el-status)
;;; sequ-el-status.el ends here
