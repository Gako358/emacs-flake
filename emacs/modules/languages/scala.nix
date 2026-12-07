_: {
  order = 1211;
  elisp = ''
    ;;; Scala
      ;; Scala language server
      (use-package scala-ts-mode
        :mode "\\.scala\\'"
        :hook (scala-ts-mode . (lambda ()
      			     (require 'lsp-metals)))
        :config
        ;; "macro" is not a grammar terminal in tree-sitter-scala and "end" is
        ;; scanner-lexed (accessible only as end_marker). Emacs 31 validates
        ;; treesit queries strictly; both tokens cause the keyword feature to be
        ;; silently disabled. Replace it with a corrected version.
        (let* ((kws (seq-filter (lambda (k) (not (member k '("macro" "end"))))
                                scala-ts--keywords))
               (fixed
                (treesit-font-lock-rules
                 :language 'scala
                 :feature 'keyword
                 `([,@kws] @font-lock-keyword-face
                   [,@scala-ts--keywords-type-qualifiers] @font-lock-keyword-face
                   (end_marker) @font-lock-keyword-face
                   (opaque_modifier) @font-lock-keyword-face
                   (infix_modifier) @font-lock-keyword-face
                   (transparent_modifier) @font-lock-keyword-face
                   (open_modifier) @font-lock-keyword-face
                   (inline_modifier) @font-lock-keyword-face
                   (infix_modifier) @font-lock-keyword-face
                   [,@scala-ts--keywords-control] @font-lock-keyword-face
                   (null_literal) @font-lock-builtin-face
                   (wildcard) @font-lock-builtin-face
                   (annotation) @font-lock-preprocessor-face
                   (indented_cases
                    (case_clause ("case") @font-lock-keyword-face))
                   (case_block
                    (case_clause ("case") @font-lock-keyword-face))))))
          (setq scala-ts--treesit-font-lock-settings
                (append fixed
                        (seq-remove
                         (lambda (s)
                           (eq (treesit-font-lock-setting-feature s) 'keyword))
                         scala-ts--treesit-font-lock-settings)))))

      (use-package lsp-metals
        :ensure t
        :after (scala-ts-mode lsp-mode)
        :custom
        (lsp-metals-server-command "metals")
        (lsp-metals-sbt-script "sbt")
        (lsp-metals-fallback-scala-version "3.8.1")
        :config
        (lsp-register-custom-settings
         '(("metals.defaultBspToBuildTool" t)
           ("metals.autoImportBuilds" "off")))

        ;; Notifications introduced by Metals 2.0 that lsp-metals does not
        ;; know about yet; without a handler every one of them raises a
        ;; warning and, for the terminal ones, a stream of them.
        (let ((handlers (lsp--client-notification-handlers
                         (gethash 'metals lsp-clients))))
          (dolist (method '("metals/syncStatus"
                            "metals/syncModes"
                            "metals/createTerminal"
                            "metals/endTerminal"
                            "metals/terminalOutput"))
            (puthash method #'ignore handlers)))

        (evil-leader/set-key
          "lsb" 'lsp-metals-build-import
          "lsc" 'lsp-metals-build-connect
          "lss" 'lsp-metals-sources-scan
          "lsd" 'lsp-metals-doctor-run
          "lsn" 'lsp-metals-new-scala-file
          "lsN" 'lsp-metals-new-scala-project
          "lst" 'lsp-metals-treeview))

      ;; Metals approval gate: Metals auto-connects via .bsp/*.json and
      ;; auto-imports build changes; gate every Metals connection/add-folder
      ;; on an explicit approval of the build-defining files, in the style of
      ;; `direnv allow`. The approval store lives outside every jail root
      ;; ($HOME dot-dirs are rejected) and is persisted across sessions.
      (defvar my/metals-gate-file
        (expand-file-name "merrinx-emacs/metals-gate.eld"
                           (or (getenv "XDG_STATE_HOME") (expand-file-name "~/.local/state"))))

      (defconst my/metals-gate-root-files-regexp
        (concat "\\`\\(?:build\\.sbt\\|.*\\.sbt\\|\\.sbtopts\\|\\.jvmopts\\|"
                "build\\.sc\\|build\\.mill\\|.*\\.mill\\|\\.mill-version\\|"
                "build\\.gradle\\(?:\\.kts\\)?\\|settings\\.gradle\\(?:\\.kts\\)?\\|"
                "pom\\.xml\\)\\'"))

      (defun my/metals-gate--real-subdir (name root)
        "Return the absolute path to NAME under ROOT, or nil if absent or a symlink.
A symlinked directory component is never traversed: it could resolve
anywhere on disk, and the approval prompt must only ever reflect files
actually inside ROOT."
        (let ((dir (expand-file-name name root)))
          (and (file-directory-p dir) (not (file-symlink-p dir)) dir)))

      (defun my/metals-gate--files (root)
        "Return the Metals build-definition and BSP/Bloop config files under ROOT."
        (let ((root (file-name-as-directory (expand-file-name root))))
          (append
           (seq-filter (lambda (f) (string-match-p my/metals-gate-root-files-regexp
                                                    (file-name-nondirectory f)))
                       (directory-files root t nil t))
           (let ((project (my/metals-gate--real-subdir "project" root)))
             (when project
               (directory-files-recursively
                project
                "\\.\\(?:sbt\\|scala\\|properties\\)\\'"
                nil
                (lambda (dir) (not (string= (file-name-nondirectory (directory-file-name dir)) "target")))
                nil)))
           (let ((bsp (my/metals-gate--real-subdir ".bsp" root)))
             (when bsp (directory-files bsp t "\\.json\\'" t)))
           (let ((bloop (my/metals-gate--real-subdir ".bloop" root)))
             (when bloop (directory-files bloop t "\\.json\\'" t))))))

      (defun my/metals-gate--unsafe-reason (file root-truename)
        "Return why FILE must not be read for the gate, or nil if it is safe.
A symlink (or any path whose resolved name leaves ROOT-TRUENAME) must
never have its target content read or displayed: a jailed agent could
otherwise use a link to exfiltrate arbitrary host files through this
unjailed prompt. It still contributes to the fingerprint so creating or
retargeting the link triggers approval."
        (let ((target (file-symlink-p file)))
          (cond
           (target (format "symlink -> %s" target))
           ((not (string-prefix-p root-truename (file-truename file)))
            "path escapes project root"))))

      (defun my/metals-gate--fingerprint (root)
        "Return a sorted (REL . SHA256) alist fingerprinting ROOT's Metals build files."
        (let* ((root (file-name-as-directory (expand-file-name root)))
               (root-truename (file-name-as-directory (file-truename root))))
          (sort (mapcar (lambda (file)
                          (cons (file-relative-name file root)
                                (let ((unsafe (my/metals-gate--unsafe-reason file root-truename)))
                                  (if unsafe
                                      (secure-hash 'sha256 unsafe)
                                    (with-temp-buffer
                                      (insert-file-contents-literally file)
                                      (secure-hash 'sha256 (current-buffer)))))))
                        (my/metals-gate--files root))
                (lambda (a b) (string< (car a) (car b))))))

      (defun my/metals-gate--diff (old new)
        "Return the (changed|added|removed . REL) entries between OLD and NEW fingerprints."
        (append
         (delq nil (mapcar (lambda (entry)
                              (let ((prev (assoc (car entry) old)))
                                (cond ((null prev) (cons 'added (car entry)))
                                      ((not (string= (cdr prev) (cdr entry))) (cons 'changed (car entry))))))
                            new))
         (delq nil (mapcar (lambda (entry)
                              (unless (assoc (car entry) new)
                                (cons 'removed (car entry))))
                            old))))

      (defun my/metals-gate--load ()
        "Return the saved Metals approvals plist, or nil if absent or corrupt."
        (when (file-exists-p my/metals-gate-file)
          (ignore-errors
            (with-temp-buffer
              (insert-file-contents my/metals-gate-file)
              (read (current-buffer))))))

      (defun my/metals-gate--save (root fingerprint)
        "Persist FINGERPRINT as the approved state for ROOT, atomically."
        (let* ((approvals (plist-get (my/metals-gate--load) :approvals))
               (approvals (cons (cons root fingerprint) (assoc-delete-all root (copy-sequence approvals))))
               (dir (file-name-directory my/metals-gate-file))
               (tmp (concat my/metals-gate-file ".tmp")))
          (make-directory dir t)
          (set-file-modes dir #o700)
          (with-temp-file tmp
            (print (list :version 1 :approvals approvals) (current-buffer)))
          (set-file-modes tmp #o600)
          (rename-file tmp my/metals-gate-file t)))

      (defun my/metals-gate-check (root)
        "Ensure ROOT's Metals build files are approved by the user.
Returns t once approved. On cancel, signals `user-error' and saves nothing."
        (let* ((root (file-name-as-directory (expand-file-name root)))
               (root-truename (file-name-as-directory (file-truename root)))
               (saved (alist-get root (plist-get (my/metals-gate--load) :approvals) nil nil #'string=))
               (current (my/metals-gate--fingerprint root))
               (diff (my/metals-gate--diff saved current)))
          (if (equal saved current)
              t
            (catch 'my/metals-gate-approved
              (while t
                (let ((choice
                       (read-multiple-choice
                        (if saved
                            (format "Metals: %d build file(s) changed in %s since your last approval."
                                    (length diff) root)
                          (format "Metals: build files for %s are not approved yet." root))
                        '((?s "show changes") (?a "approve and start") (?c "cancel")))))
                  (pcase (car choice)
                    (?s
                     (with-current-buffer (get-buffer-create "*Metals build approval*")
                       (erase-buffer)
                       (dolist (entry diff)
                         (insert (format "%s  %s\n" (car entry) (cdr entry))))
                       (dolist (entry diff)
                         (unless (eq (car entry) 'removed)
                           (let* ((file (expand-file-name (cdr entry) root))
                                  (unsafe (my/metals-gate--unsafe-reason file root-truename)))
                             (if unsafe
                                 (insert (format "\n--- %s (%s) ---\n" (cdr entry) unsafe))
                               (let ((attrs (file-attributes file)))
                                 (when (and attrs (<= (file-attribute-size attrs) 65536))
                                   (insert (format "\n--- %s ---\n" (cdr entry)))
                                   (insert-file-contents-literally file)
                                   (goto-char (point-max))))))))
                       (display-buffer (current-buffer))))
                    (?a
                     (let ((recheck (my/metals-gate--fingerprint root)))
                       (if (equal recheck current)
                           (progn (my/metals-gate--save root recheck)
                                  (throw 'my/metals-gate-approved t))
                         (setq current recheck
                               diff (my/metals-gate--diff saved current)))))
                    (?c (user-error "Metals start cancelled; build files for %s are not approved" root)))))))))

      (defun my/metals-gate--start-connection (orig-fn session client project-root)
        "Gate :around `lsp--start-connection' for the Metals server."
        (if (eq (lsp--client-server-id client) 'metals)
            (progn
              (dolist (root (delete-dups (cons project-root
                                                (copy-sequence
                                                 (gethash 'metals (lsp-session-server-id->folders session))))))
                (my/metals-gate-check root))
              (funcall orig-fn session client project-root))
          (funcall orig-fn session client project-root)))

      (defun my/metals-gate--find-multiroot (orig-fn session client project-root)
        "Gate :around `lsp--find-multiroot-workspace' for the Metals server."
        (if (eq (lsp--client-server-id client) 'metals)
            (progn
              (my/metals-gate-check project-root)
              (funcall orig-fn session client project-root))
          (funcall orig-fn session client project-root)))

      (with-eval-after-load 'lsp-mode
        (advice-add 'lsp--start-connection :around #'my/metals-gate--start-connection)
        (advice-add 'lsp--find-multiroot-workspace :around #'my/metals-gate--find-multiroot))
  '';
}
