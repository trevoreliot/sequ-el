;;; sequ-el-treemacs.el --- Dedicated database explorer & fuzzy table finder -*- lexical-binding: t; -*-

;; Copyright (C) 2026 sequ-el contributors
;; Author: sequ-el contributors
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:
;; Standalone `*sequ-el Explorer*' side buffer (`lsp-treemacs' pattern),
;; completely independent of Treemacs's file-project sidebar, rendering the
;; cached hierarchy:
;;   Connection -> Schema -> Tables / Views / Functions -> Columns (name : type)
;; Also provides `sequ-el-find-table' (`SPC m f') fuzzy-searching all cached
;; tables and views across the active connection.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'sequ-el-rpc)
(require 'sequ-el-results)
(require 'sequ-el-capf)

;; Optional Evil / Treemacs / sequ-el declarations for warning-free byte-compile.
(defvar sequ-el-connections)
(defvar sequ-el-current-connection)
(defvar sequ-el-default-limit)
(defvar sequ-el-max-cell-chars)
(defvar treemacs-width)
(declare-function sequ-el-refresh-schema "sequ-el" (&optional conn-id))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

(defgroup sequ-el-treemacs nil
  "Database explorer and fuzzy table finder settings for sequ-el."
  :group 'sequ-el
  :prefix "sequ-el-explorer-")

(defcustom sequ-el-explorer-buffer-name "*sequ-el Explorer*"
  "Name of the dedicated database explorer side buffer."
  :type 'string
  :group 'sequ-el-treemacs)

(defcustom sequ-el-explorer-describe-buffer-name "*sequ-el describe*"
  "Name of the column metadata summary buffer opened by `d'."
  :type 'string
  :group 'sequ-el-treemacs)

(defcustom sequ-el-explorer-side 'right
  "Side of the frame where `*sequ-el Explorer*' opens (`left' or `right')."
  :type '(choice (const left) (const right))
  :group 'sequ-el-treemacs)

(defcustom sequ-el-explorer-width 36
  "Window width of `*sequ-el Explorer*' when `treemacs-width' is unavailable."
  :type 'integer
  :group 'sequ-el-treemacs)

;;; Faces

(defface sequ-el-explorer-conn-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for connection root nodes in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-schema-face
  '((t :inherit font-lock-type-face :weight bold))
  "Face for schema nodes in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-category-face
  '((t :inherit shadow :weight bold))
  "Face for Tables / Views / Functions category nodes."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-table-face
  '((t :inherit default))
  "Face for table nodes in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-view-face
  '((t :inherit font-lock-function-name-face))
  "Face for view nodes in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-function-face
  '((t :inherit font-lock-builtin-face))
  "Face for function nodes in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-column-face
  '((t :inherit font-lock-variable-name-face))
  "Face for column name labels in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

(defface sequ-el-explorer-type-face
  '((t :inherit font-lock-comment-face))
  "Face for column data types and annotations in `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs)

;;; Buffer-Local State

(defvar-local sequ-el-explorer--expanded nil
  "Hash table mapping explorer node keys to expanded boolean state.")

(defvar-local sequ-el-explorer--source-buffer nil
  "Originating SQL buffer used for table preview results.")

;;; Helpers

(defun sequ-el-treemacs--quote-ident (ident)
  "Quote IDENT with double quotes only when needed for SQL safety."
  (if (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*\\'" ident)
      ident
    (concat "\"" (string-replace "\"" "\"\"" ident) "\"")))

(defun sequ-el-treemacs--qualify-object (schema table)
  "Return qualified `schema.table' string for SCHEMA and TABLE."
  (if (and schema (not (string-empty-p schema)))
      (format "%s.%s"
              (sequ-el-treemacs--quote-ident schema)
              (sequ-el-treemacs--quote-ident table))
    (sequ-el-treemacs--quote-ident table)))

(defun sequ-el-explorer--node-at-point (&optional pos)
  "Return the explorer node plist on the line at POS (default `point')."
  (save-excursion
    (goto-char (or pos (point)))
    (get-text-property (line-beginning-position) 'sequ-el-explorer-node)))

(defun sequ-el-explorer--expanded-p (key default)
  "Return whether node KEY is expanded, falling back to DEFAULT."
  (if (null sequ-el-explorer--expanded)
      default
    (let ((val (gethash key sequ-el-explorer--expanded 'unset)))
      (if (eq val 'unset) default val))))

(defun sequ-el-explorer--set-expanded (key state)
  "Set expanded STATE for node KEY in `sequ-el-explorer--expanded'."
  (unless sequ-el-explorer--expanded
    (setq sequ-el-explorer--expanded (make-hash-table :test #'equal)))
  (puthash key state sequ-el-explorer--expanded))

(defun sequ-el-explorer--sorted-values (ht)
  "Return values of hash-table HT sorted by `:name'."
  (let (items)
    (when ht
      (maphash (lambda (_k v) (push v items)) ht))
    (sort items (lambda (a b)
                  (string< (or (plist-get a :name) "")
                           (or (plist-get b :name) ""))))))

(defun sequ-el-explorer--known-connections ()
  "Return sorted list of connection IDs from config and in-memory schema cache."
  (let ((seen (make-hash-table :test #'equal))
        (conns nil))
    (when (boundp 'sequ-el-connections)
      (dolist (entry sequ-el-connections)
        (let ((cid (car entry)))
          (unless (gethash cid seen)
            (puthash cid t seen)
            (push cid conns)))))
    (maphash (lambda (cid _val)
               (unless (gethash cid seen)
                 (puthash cid t seen)
                 (push cid conns)))
             sequ-el-capf--cache)
    (nreverse conns)))

(defun sequ-el-explorer--insert-line (depth glyph label suffix face node-plist)
  "Insert a single explorer tree line with NODE-PLIST text property."
  (let ((start (point))
        (indent (make-string (* depth 2) ?\s)))
    (insert indent
            (if glyph (concat glyph " ") "")
            (propertize label 'face face)
            (if (and suffix (not (string-empty-p suffix)))
                (propertize suffix 'face 'sequ-el-explorer-type-face)
              "")
            "\n")
    (put-text-property start (point) 'sequ-el-explorer-node node-plist)))

;;; Tree Renderer (Strictly Cache-Backed, Zero DB Hits)

(defun sequ-el-explorer--render (&optional preserve-key)
  "Render `*sequ-el Explorer*' strictly from `sequ-el-capf--cache'."
  (let ((target-key (or preserve-key
                        (plist-get (sequ-el-explorer--node-at-point) :key)))
        (inhibit-read-only t)
        (conns (sequ-el-explorer--known-connections))
        (active-conn (and (buffer-live-p sequ-el-explorer--source-buffer)
                          (with-current-buffer sequ-el-explorer--source-buffer
                            sequ-el-current-connection))))
    (unless sequ-el-explorer--expanded
      (setq sequ-el-explorer--expanded (make-hash-table :test #'equal)))
    (erase-buffer)
    (setq-local header-line-format
                (propertize
                 " sequ-el Explorer  [RET: preview | y: yank | d: describe | r: refresh | q: close]"
                 'face 'sequ-el-results-status-face))
    (if (null conns)
        (insert (propertize
                 "No connections configured or cached.\n\nConfigure `sequ-el-connections' or connect via SPC m c.\n"
                 'face 'sequ-el-explorer-type-face))
      (dolist (cid conns)
        (let* ((cache (sequ-el-capf-get-cache cid))
               (conn-key (list 'conn cid))
               (conn-open (sequ-el-explorer--expanded-p
                           conn-key
                           (or (equal cid active-conn) (= (length conns) 1))))
               (state (plist-get (sequ-el-rpc-connection-state cid) :state))
               (status-suffix (concat
                               (if (equal cid active-conn) " *" "")
                               (if state (format " [%s]" state) "")
                               (if cache "" " (no cache — press r)"))))
          (sequ-el-explorer--insert-line
           0 (if conn-open "▾" "▸") cid status-suffix
           'sequ-el-explorer-conn-face
           (list :kind 'conn :key conn-key :conn-id cid :name cid))
          (when (and conn-open cache)
            (let ((schema-ht (plist-get cache :schemas)))
              (dolist (sname (plist-get cache :schema-names))
                (let* ((s-entry (gethash (downcase sname) schema-ht))
                       (s-key (list 'schema cid sname))
                       (s-open (sequ-el-explorer--expanded-p s-key t))
                       (tables (sequ-el-explorer--sorted-values
                                (plist-get s-entry :tables)))
                       (views (sequ-el-explorer--sorted-values
                               (plist-get s-entry :views)))
                       (fns (plist-get s-entry :functions)))
                  (sequ-el-explorer--insert-line
                   1 (if s-open "▾" "▸") sname
                   (format " (%d)" (+ (length tables) (length views)))
                   'sequ-el-explorer-schema-face
                   (list :kind 'schema :key s-key :conn-id cid
                         :schema sname :name sname :schema-entry s-entry))
                  (when s-open
                    ;; Tables category
                    (when tables
                      (let* ((cat-key (list 'cat cid sname 'tables))
                             (cat-open (sequ-el-explorer--expanded-p cat-key t)))
                        (sequ-el-explorer--insert-line
                         2 (if cat-open "▾" "▸") "Tables"
                         (format " (%d)" (length tables))
                         'sequ-el-explorer-category-face
                         (list :kind 'category :key cat-key :conn-id cid
                               :schema sname :name "Tables"))
                        (when cat-open
                          (dolist (tbl tables)
                            (sequ-el-explorer--render-object cid sname tbl)))))
                    ;; Views category
                    (when views
                      (let* ((cat-key (list 'cat cid sname 'views))
                             (cat-open (sequ-el-explorer--expanded-p cat-key t)))
                        (sequ-el-explorer--insert-line
                         2 (if cat-open "▾" "▸") "Views"
                         (format " (%d)" (length views))
                         'sequ-el-explorer-category-face
                         (list :kind 'category :key cat-key :conn-id cid
                               :schema sname :name "Views"))
                        (when cat-open
                          (dolist (vw views)
                            (sequ-el-explorer--render-object cid sname vw)))))
                    ;; Functions category
                    (when fns
                      (let* ((cat-key (list 'cat cid sname 'functions))
                             (cat-open (sequ-el-explorer--expanded-p cat-key nil)))
                        (sequ-el-explorer--insert-line
                         2 (if cat-open "▾" "▸") "Functions"
                         (format " (%d)" (length fns))
                         'sequ-el-explorer-category-face
                         (list :kind 'category :key cat-key :conn-id cid
                               :schema sname :name "Functions"))
                        (when cat-open
                          (dolist (fn fns)
                            (let* ((fname (plist-get fn :name))
                                   (args (or (plist-get fn :arguments) ""))
                                   (ret (or (plist-get fn :return-type) ""))
                                   (f-key (list 'fn cid sname fname args)))
                              (sequ-el-explorer--insert-line
                               3 "ƒ" fname
                               (format "(%s)%s" args
                                       (if (string-empty-p ret) "" (format " : %s" ret)))
                               'sequ-el-explorer-function-face
                               (list :kind 'function :key f-key :conn-id cid
                                     :schema sname :name fname :fn fn)))))))))))))))
    ;; Restore point to preserved node key if found
    (goto-char (point-min))
    (when target-key
      (let ((found nil))
        (while (and (not found) (not (eobp)))
          (if (equal (plist-get (sequ-el-explorer--node-at-point) :key) target-key)
              (setq found t)
            (forward-line 1)))
        (unless found
          (goto-char (point-min)))))))

(defun sequ-el-explorer--render-object (cid sname obj)
  "Render table or view OBJ and its expandable columns under CID/SNAME."
  (let* ((oname (plist-get obj :name))
         (otype (plist-get obj :type))
         (cols (plist-get obj :columns))
         (o-key (list 'obj cid sname otype oname))
         (o-open (sequ-el-explorer--expanded-p o-key nil))
         (face (if (eq otype 'view)
                   'sequ-el-explorer-view-face
                 'sequ-el-explorer-table-face)))
    (sequ-el-explorer--insert-line
     3 (if o-open "▾" "▸") oname
     (format " (%d cols)" (length cols))
     face
     (list :kind otype :key o-key :conn-id cid :schema sname
           :name oname :obj obj))
    (when o-open
      (dolist (col cols)
        (let* ((cname (plist-get col :name))
               (rtype (or (plist-get col :raw-type) "UNKNOWN"))
               (nullable (plist-get col :nullable))
               (c-key (list 'col cid sname oname cname)))
          (sequ-el-explorer--insert-line
           4 "•" cname
           (format " : %s%s" rtype (if nullable "" " NOT NULL"))
           'sequ-el-explorer-column-face
           (list :kind 'column :key c-key :conn-id cid :schema sname
                 :parent-table oname :name cname :obj obj :col col)))))))

(defun sequ-el-explorer--on-schema-updated (_conn-id)
  "Re-render `*sequ-el Explorer*' when cached schema data changes."
  (when-let* ((buf (get-buffer sequ-el-explorer-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'sequ-el-explorer-mode)
          (sequ-el-explorer--render))))))

;;; Node Actions (RET, y, r, d, TAB)

(defun sequ-el-explorer-preview-object (conn-id schema table &optional source-buffer no-pop)
  "Preview top `sequ-el-default-limit' rows of SCHEMA.TABLE on CONN-ID."
  (let* ((qualified (sequ-el-treemacs--qualify-object schema table))
         (sql (format "SELECT * FROM %s" qualified))
         (limit (if (boundp 'sequ-el-default-limit) sequ-el-default-limit 500))
         (max-chars (if (boundp 'sequ-el-max-cell-chars) sequ-el-max-cell-chars 4096))
         (src-buf (if (buffer-live-p source-buffer) source-buffer (current-buffer))))
    (sequ-el-rpc-execute
     conn-id sql
     :limit limit
     :max-cell-chars max-chars
     :buffer src-buf
     :success-fn (lambda (result)
                   (sequ-el-results-display
                    result
                    (list :conn-id conn-id
                          :sql sql
                          :source-buffer src-buf
                          :limit limit
                          :max-cell-chars max-chars)
                    no-pop))
     :error-fn (lambda (err)
                 (message "sequ-el [%s] preview error: %s"
                          conn-id (or (plist-get err :message) err))))))

(defun sequ-el-explorer-toggle-node ()
  "Toggle expand/collapse of the explorer node at point (`TAB')."
  (interactive)
  (when-let* ((node (sequ-el-explorer--node-at-point))
              (kind (plist-get node :kind))
              (key (plist-get node :key)))
    (when (memq kind '(conn schema category table view))
      (let ((cur (sequ-el-explorer--expanded-p
                  key (memq kind '(conn schema category)))))
        (sequ-el-explorer--set-expanded key (not cur))
        (sequ-el-explorer--render key)))))

(defun sequ-el-explorer-expand-node ()
  "Expand the explorer node at point (`l' / `zo')."
  (interactive)
  (when-let* ((node (sequ-el-explorer--node-at-point))
              (kind (plist-get node :kind))
              (key (plist-get node :key)))
    (when (memq kind '(conn schema category table view))
      (sequ-el-explorer--set-expanded key t)
      (sequ-el-explorer--render key))))

(defun sequ-el-explorer-collapse-node ()
  "Collapse the explorer node at point (`h' / `zc')."
  (interactive)
  (when-let* ((node (sequ-el-explorer--node-at-point))
              (kind (plist-get node :kind))
              (key (plist-get node :key)))
    (when (memq kind '(conn schema category table view))
      (sequ-el-explorer--set-expanded key nil)
      (sequ-el-explorer--render key))))

(defun sequ-el-explorer-ret ()
  "Preview top 500 rows for table/view at point, or toggle container node (`RET')."
  (interactive)
  (let ((node (sequ-el-explorer--node-at-point)))
    (unless node
      (user-error "No explorer node at point"))
    (pcase (plist-get node :kind)
      ((or 'table 'view)
       (sequ-el-explorer-preview-object
        (plist-get node :conn-id)
        (plist-get node :schema)
        (plist-get node :name)
        sequ-el-explorer--source-buffer))
      ('column
       (sequ-el-explorer-preview-object
        (plist-get node :conn-id)
        (plist-get node :schema)
        (plist-get node :parent-table)
        sequ-el-explorer--source-buffer))
      ((or 'conn 'schema 'category)
       (sequ-el-explorer-toggle-node))
      ('function
       (sequ-el-explorer-describe))
      (_ nil))))

(defun sequ-el-explorer-yank ()
  "Yank qualified `schema.table' (or identifier) for the node at point (`y')."
  (interactive)
  (let ((node (sequ-el-explorer--node-at-point)))
    (unless node
      (user-error "No explorer node at point"))
    (let ((text
           (pcase (plist-get node :kind)
             ((or 'table 'view 'function)
              (sequ-el-treemacs--qualify-object
               (plist-get node :schema)
               (plist-get node :name)))
             ('column (plist-get node :name))
             ('schema (plist-get node :schema))
             ('conn (plist-get node :conn-id))
             (_ (plist-get node :name)))))
      (kill-new text)
      (message "Yanked `%s'" text)
      text)))

(defun sequ-el-explorer-refresh ()
  "Refresh cached schema for the connection node at point (`r')."
  (interactive)
  (let* ((node (sequ-el-explorer--node-at-point))
         (conn-id (or (plist-get node :conn-id)
                      (and (buffer-live-p sequ-el-explorer--source-buffer)
                           (with-current-buffer sequ-el-explorer--source-buffer
                             sequ-el-current-connection)))))
    (unless conn-id
      (user-error "No connection at point to refresh"))
    (sequ-el-refresh-schema conn-id)))

(defun sequ-el-explorer-describe (&optional no-pop)
  "Show column metadata summary for the table/view/function at point (`d').
When NO-POP is non-nil, populate the summary buffer without displaying it."
  (interactive)
  (let ((node (sequ-el-explorer--node-at-point)))
    (unless node
      (user-error "No explorer node at point"))
    (let* ((obj (plist-get node :obj))
           (fn (plist-get node :fn))
           (buf (get-buffer-create sequ-el-explorer-describe-buffer-name)))
      (cond
       (obj
        (let* ((schema (plist-get node :schema))
               (name (plist-get obj :name))
               (otype (plist-get obj :type))
               (cols (plist-get obj :columns))
               (name-w (max 6 (cl-loop for c in cols
                                       maximize (length (or (plist-get c :name) "")))))
               (type-w (max 4 (cl-loop for c in cols
                                       maximize (length (or (plist-get c :raw-type) "")))))
               (sep (propertize " | " 'face 'sequ-el-results-separator-face)))
          (with-current-buffer buf
            (special-mode)
            (let ((inhibit-read-only t))
              (erase-buffer)
              (setq-local header-line-format
                          (propertize
                           (format " %s.%s (%s, %d columns)"
                                   schema name otype (length cols))
                           'face 'sequ-el-results-status-face))
              (insert
               (propertize (format (format "%%-%ds" name-w) "Column")
                           'face 'sequ-el-results-header-face)
               sep
               (propertize (format (format "%%-%ds" type-w) "Type")
                           'face 'sequ-el-results-header-face)
               sep
               (propertize (format "%-8s" "Kind") 'face 'sequ-el-results-header-face)
               sep
               (propertize "Nullable" 'face 'sequ-el-results-header-face)
               "\n"
               (propertize (concat (make-string name-w ?-) "-+-"
                                   (make-string type-w ?-) "-+-"
                                   (make-string 8 ?-) "-+-"
                                   (make-string 8 ?-))
                           'face 'sequ-el-results-separator-face)
               "\n")
              (dolist (c cols)
                (let ((cname (or (plist-get c :name) ""))
                      (rtype (or (plist-get c :raw-type) ""))
                      (ckind (or (plist-get c :kind) "unknown"))
                      (nullable (plist-get c :nullable)))
                  (insert
                   (propertize (format (format "%%-%ds" name-w) cname)
                               'face 'sequ-el-explorer-column-face)
                   sep
                   (propertize (format (format "%%-%ds" type-w) rtype)
                               'face 'font-lock-type-face)
                   sep
                   (format "%-8s" ckind)
                   sep
                   (if nullable "YES" "NO")
                   "\n")))
              (goto-char (point-min))))))
       (fn
        (with-current-buffer buf
          (special-mode)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (format "Function: %s.%s\nArguments: %s\nReturns:   %s\n"
                            (plist-get node :schema)
                            (plist-get fn :name)
                            (or (plist-get fn :arguments) "")
                            (or (plist-get fn :return-type) "")))
            (goto-char (point-min)))))
       (t
        (user-error "Select a table, view, column, or function to describe")))
      (unless no-pop
        (display-buffer buf '((display-buffer-reuse-window
                               display-buffer-below-selected)
                              (window-height . 0.3))))
      buf)))

;;; Major Mode & Side-Window Toggle

(defvar sequ-el-explorer-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "TAB") #'sequ-el-explorer-toggle-node)
    (define-key map (kbd "<tab>") #'sequ-el-explorer-toggle-node)
    (define-key map (kbd "RET") #'sequ-el-explorer-ret)
    (define-key map (kbd "y") #'sequ-el-explorer-yank)
    (define-key map (kbd "r") #'sequ-el-explorer-refresh)
    (define-key map (kbd "d") #'sequ-el-explorer-describe)
    (define-key map (kbd "l") #'sequ-el-explorer-expand-node)
    (define-key map (kbd "h") #'sequ-el-explorer-collapse-node)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `sequ-el-explorer-mode'.")

(define-derived-mode sequ-el-explorer-mode special-mode "sequ-el-explorer"
  "Dedicated read-only tree mode for `*sequ-el Explorer*'."
  :group 'sequ-el-treemacs
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (buffer-disable-undo))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'sequ-el-explorer-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* 'normal sequ-el-explorer-mode-map
      (kbd "TAB") #'sequ-el-explorer-toggle-node
      (kbd "<tab>") #'sequ-el-explorer-toggle-node
      (kbd "za") #'sequ-el-explorer-toggle-node
      (kbd "zo") #'sequ-el-explorer-expand-node
      (kbd "zc") #'sequ-el-explorer-collapse-node
      (kbd "l") #'sequ-el-explorer-expand-node
      (kbd "h") #'sequ-el-explorer-collapse-node
      (kbd "RET") #'sequ-el-explorer-ret
      (kbd "y") #'sequ-el-explorer-yank
      (kbd "r") #'sequ-el-explorer-refresh
      (kbd "d") #'sequ-el-explorer-describe
      (kbd "q") #'quit-window)))

;;;###autoload
(defun sequ-el-explorer-open (&optional no-select)
  "Open or refresh `*sequ-el Explorer*' in a dedicated side window.
When NO-SELECT is non-nil, do not move focus into the explorer window."
  (interactive)
  (let* ((src-buf (unless (derived-mode-p 'sequ-el-explorer-mode)
                    (current-buffer)))
         (buf (get-buffer-create sequ-el-explorer-buffer-name))
         (width (if (boundp 'treemacs-width) treemacs-width sequ-el-explorer-width)))
    (with-current-buffer buf
      (unless (derived-mode-p 'sequ-el-explorer-mode)
        (sequ-el-explorer-mode))
      (when (buffer-live-p src-buf)
        (setq sequ-el-explorer--source-buffer src-buf))
      (sequ-el-explorer--render))
    (let ((win (display-buffer-in-side-window
                buf
                `((side . ,sequ-el-explorer-side)
                  (slot . 0)
                  (window-width . ,width)
                  (preserve-size . (t . nil))))))
      (when (and win (not no-select))
        (select-window win))
      buf)))

;;;###autoload
(defun sequ-el-explorer-toggle ()
  "Toggle the standalone `*sequ-el Explorer*' side window (`SPC m t')."
  (interactive)
  (let ((win (get-buffer-window sequ-el-explorer-buffer-name)))
    (if (and win (window-live-p win))
        (delete-window win)
      (sequ-el-explorer-open))))

;;; Fuzzy Table Finder (`M-x sequ-el-find-table', `SPC m f')

(defun sequ-el-treemacs--table-candidates (conn-id)
  "Return alist of (QUALIFIED-NAME . OBJ) for cached tables/views in CONN-ID."
  (when-let* ((cache (sequ-el-capf-get-cache conn-id)))
    (let ((entries nil))
      (dolist (obj (plist-get cache :all-objects))
        (let ((qual (sequ-el-treemacs--qualify-object
                     (plist-get obj :schema)
                     (plist-get obj :name))))
          (push (cons qual obj) entries)))
      (sort entries (lambda (a b) (string< (car a) (car b)))))))

;;;###autoload
(defun sequ-el-find-table (&optional insert-only)
  "Fuzzy-search all cached tables and views for the active connection (`SPC m f').
Opens a top-500 preview in `sequ-el-results-mode', or with prefix argument
INSERT-ONLY inserts the qualified `schema.table' at point."
  (interactive "P")
  (let ((conn-id (and (boundp 'sequ-el-current-connection)
                      sequ-el-current-connection)))
    (unless conn-id
      (user-error "No active sequ-el connection; run `sequ-el-connect' first"))
    (let ((candidates (sequ-el-treemacs--table-candidates conn-id)))
      (unless candidates
        (user-error "No cached tables for `%s'; run `sequ-el-refresh-schema' (SPC m R)"
                    conn-id))
      (let* ((ann-fn (lambda (cand)
                       (when-let* ((obj (cdr (assoc cand candidates))))
                         (format "  [%s, %d cols]"
                                 (plist-get obj :type)
                                 (length (plist-get obj :columns))))))
             (completion-extra-properties (list :annotation-function ann-fn))
             (chosen (completing-read
                      (format "sequ-el [%s] table: " conn-id)
                      (mapcar #'car candidates)
                      nil t))
             (obj (cdr (assoc chosen candidates))))
        (when obj
          (if insert-only
              (insert chosen)
            (sequ-el-explorer-preview-object
             conn-id
             (plist-get obj :schema)
             (plist-get obj :name)
             (current-buffer)))
          chosen)))))

(add-hook 'sequ-el-schema-updated-hook #'sequ-el-explorer--on-schema-updated)

(provide 'sequ-el-treemacs)
;;; sequ-el-treemacs.el ends here
