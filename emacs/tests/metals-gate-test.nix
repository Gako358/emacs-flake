{ pkgs, emacs }:
let
  scalaModule = import ../modules/languages/scala.nix { };
  production = pkgs.writeText "metals-gate-production.el" scalaModule.elisp;

  testEl = pkgs.writeText "metals-gate-test.el" ''
    (require 'ert)
    (require 'cl-lib)

    (dolist (dir (split-string (or (getenv "EMACSLOADPATH") "") path-separator t))
      (add-to-list 'load-path dir))
    (require 'lsp-mode)

    (defvar my/metals-gate-test-source "${production}")

    (defun load-production-form (symbol)
      (with-temp-buffer
        (insert-file-contents my/metals-gate-test-source)
        (goto-char (point-min))
        (let (form)
          (while (and (not form) (not (eobp)))
            (let ((candidate (read (current-buffer))))
              (when (and (listp candidate)
                         (memq (car candidate) '(defvar defconst defun))
                         (eq (cadr candidate) symbol))
                (setq form candidate))))
          (unless form
            (error "Production form not found: %s" symbol))
          form)))

    (defun load-production-install ()
      (with-temp-buffer
        (insert-file-contents my/metals-gate-test-source)
        (goto-char (point-min))
        (let (form)
          (while (and (not form) (not (eobp)))
            (let ((candidate (read (current-buffer))))
              (when (and (listp candidate) (eq (car candidate) 'with-eval-after-load))
                (setq form candidate))))
          (unless form
            (error "Production install form not found"))
          form)))

    (dolist (symbol '(my/metals-gate-file
                      my/metals-gate-root-files-regexp
                      my/metals-gate--real-subdir
                      my/metals-gate--files
                      my/metals-gate--unsafe-reason
                      my/metals-gate--fingerprint
                      my/metals-gate--diff
                      my/metals-gate--load
                      my/metals-gate--save
                      my/metals-gate-check
                      my/metals-gate--start-connection
                      my/metals-gate--find-multiroot))
      (eval (load-production-form symbol)))

    (eval (load-production-install))

    (defun my/metals-gate-test--make-project ()
      (let ((root (file-name-as-directory (make-temp-file "metals-gate-project-" t))))
        (make-directory (expand-file-name "project" root) t)
        (make-directory (expand-file-name ".bsp" root) t)
        (with-temp-file (expand-file-name "build.sbt" root) (insert "name := \"x\"\n"))
        (with-temp-file (expand-file-name "project/plugins.sbt" root) (insert "addSbtPlugin(1)\n"))
        (with-temp-file (expand-file-name "project/build.properties" root) (insert "sbt.version=1.9.0\n"))
        (with-temp-file (expand-file-name ".bsp/sbt.json" root) (insert "{}\n"))
        root))

    (defmacro my/with-metals-gate-test (var &rest body)
      (declare (indent 1))
      `(let* ((my/metals-gate-test--state-dir (make-temp-file "metals-gate-store-" t))
              (my/metals-gate-file (expand-file-name "metals-gate.eld" my/metals-gate-test--state-dir))
              (,var (my/metals-gate-test--make-project)))
         (unwind-protect
             (progn ,@body)
           (ignore-errors (delete-directory my/metals-gate-test--state-dir t))
           (ignore-errors (delete-directory ,var t)))))

    (defmacro my/with-rmc-answers (answers &rest body)
      "Stub `read-multiple-choice' with ANSWERS, a list of chars or (char . side-effect-fn)."
      (declare (indent 1))
      `(let ((my/metals-gate-test--queue (copy-sequence ,answers)))
         (cl-letf (((symbol-function 'read-multiple-choice)
                    (lambda (prompt choices)
                      (let ((item (pop my/metals-gate-test--queue)))
                        (unless item (error "metals-gate-test: no stubbed answer for prompt: %s" prompt))
                        (let ((char (if (consp item) (car item) item)))
                          (when (consp item) (funcall (cdr item)))
                          (or (assoc char choices)
                              (error "metals-gate-test: stubbed answer %c not offered" char)))))))
           ,@body)))

    (defun my/metals-gate-test--approvals (root)
      (alist-get (file-name-as-directory (expand-file-name root))
                 (plist-get (my/metals-gate--load) :approvals) nil nil #'string=))

    (ert-deftest metals-gate-cancel-no-approval ()
      (my/with-metals-gate-test root
        (let ((orig-called nil))
          (my/with-rmc-answers (list ?c)
            (should-error
             (my/metals-gate--start-connection
              (lambda (&rest _) (setq orig-called t))
              (make-lsp-session) (make-lsp--client :server-id 'metals :multi-root t) root)
             :type 'user-error))
          (should-not orig-called)
          (should-not (file-exists-p my/metals-gate-file)))))

    (ert-deftest metals-gate-approve ()
      (my/with-metals-gate-test root
        (let ((orig-called nil))
          (my/with-rmc-answers (list ?a)
            (my/metals-gate--start-connection
             (lambda (&rest _) (setq orig-called t))
             (make-lsp-session) (make-lsp--client :server-id 'metals :multi-root t) root))
          (should orig-called)
          (should (file-exists-p my/metals-gate-file))
          (should (= (file-modes my/metals-gate-file) #o600))
          (should (eq (plist-get (my/metals-gate--load) :version) 1))
          (should (my/metals-gate-test--approvals root)))))

    (ert-deftest metals-gate-unchanged-no-prompt ()
      (my/with-metals-gate-test root
        (my/with-rmc-answers (list ?a) (my/metals-gate-check root))
        (my/with-rmc-answers nil (should (my/metals-gate-check root)))))

    (ert-deftest metals-gate-changed-build-sbt-show ()
      (my/with-metals-gate-test root
        (my/with-rmc-answers (list ?a) (my/metals-gate-check root))
        (with-temp-file (expand-file-name "build.sbt" root) (insert "name := \"y\"\n"))
        (my/with-rmc-answers (list ?s ?c)
          (should-error (my/metals-gate-check root) :type 'user-error))
        (with-current-buffer (get-buffer "*Metals build approval*")
          (should (string-match-p "changed  build\\.sbt" (buffer-string)))
          (should (string-match-p "name := \"y\"" (buffer-string))))))

    (ert-deftest metals-gate-diff-added-removed-ignored ()
      (my/with-metals-gate-test root
        (my/with-rmc-answers (list ?a) (my/metals-gate-check root))
        (let ((saved (my/metals-gate-test--approvals root)))
          (make-directory (expand-file-name ".bloop" root) t)
          (with-temp-file (expand-file-name ".bloop/x.json" root) (insert "{}\n"))
          (delete-file (expand-file-name "project/plugins.sbt" root))
          (make-directory (expand-file-name "project/target" root) t)
          (with-temp-file (expand-file-name "project/target/x.sbt" root) (insert "ignored\n"))
          (let* ((current (my/metals-gate--fingerprint root))
                 (diff (my/metals-gate--diff saved current)))
            (should (member '(added . ".bloop/x.json") diff))
            (should (member '(removed . "project/plugins.sbt") diff))
            (should-not (assoc "project/target/x.sbt" current))))))

    (ert-deftest metals-gate-reprompt-on-change-during-prompt ()
      (my/with-metals-gate-test root
        (my/with-rmc-answers (list ?a) (my/metals-gate-check root))
        (with-temp-file (expand-file-name "build.sbt" root) (insert "name := \"y\"\n"))
        (my/with-rmc-answers
            (list (cons ?a (lambda () (with-temp-file (expand-file-name "build.sbt" root)
                                        (insert "name := \"z\"\n"))))
                  ?a)
          (my/metals-gate-check root))
        (my/with-rmc-answers nil (should (my/metals-gate-check root)))))

    (ert-deftest metals-gate-corrupt-file-prompts ()
      (my/with-metals-gate-test root
        (make-directory (file-name-directory my/metals-gate-file) t)
        (with-temp-file my/metals-gate-file (insert "not valid lisp ("))
        (my/with-rmc-answers (list ?c)
          (should-error (my/metals-gate-check root) :type 'user-error))))

    (ert-deftest metals-gate-non-metals-client-no-prompt ()
      (my/with-metals-gate-test root
        (let ((orig-called nil))
          (my/with-rmc-answers nil
            (my/metals-gate--start-connection
             (lambda (&rest _) (setq orig-called t))
             (make-lsp-session) (make-lsp--client :server-id 'pyright :multi-root t) root))
          (should orig-called))))

    (ert-deftest metals-gate-extra-root-gated ()
      (my/with-metals-gate-test root
        (let ((extra (my/metals-gate-test--make-project)))
          (unwind-protect
              (progn
                (my/with-rmc-answers (list ?a) (my/metals-gate-check root))
                (let* ((session (make-lsp-session))
                       (client (make-lsp--client :server-id 'metals :multi-root t))
                       (orig-called nil))
                  (puthash 'metals (list extra) (lsp-session-server-id->folders session))
                  (my/with-rmc-answers (list ?c)
                    (should-error
                     (my/metals-gate--start-connection
                      (lambda (&rest _) (setq orig-called t)) session client root)
                     :type 'user-error))
                  (should-not orig-called)))
            (ignore-errors (delete-directory extra t))))))

    (ert-deftest metals-gate-find-multiroot-advice-gates ()
      (my/with-metals-gate-test root
        (my/with-rmc-answers (list ?c)
          (should-error
           (lsp--find-multiroot-workspace
            (make-lsp-session) (make-lsp--client :server-id 'metals :multi-root t) root)
           :type 'user-error))))

    (ert-deftest metals-gate-advices-installed ()
      (should (fboundp 'my/metals-gate--start-connection))
      (should (fboundp 'my/metals-gate--find-multiroot))
      (should (advice-member-p #'my/metals-gate--start-connection 'lsp--start-connection))
      (should (advice-member-p #'my/metals-gate--find-multiroot 'lsp--find-multiroot-workspace)))

    (ert-deftest metals-gate-real-start-connection ()
      (my/with-metals-gate-test root
        (let ((start-count 0))
          (cl-letf (((symbol-function 'lsp--start-workspace)
                     (lambda (&rest _) (setq start-count (1+ start-count)) 'fake-workspace)))
            (my/with-rmc-answers (list ?c)
              (should-error
               (lsp--start-connection
                (make-lsp-session) (make-lsp--client :server-id 'metals :multi-root t) root)
               :type 'user-error))
            (should (= start-count 0))
            (my/with-rmc-answers (list ?a)
              (lsp--start-connection
               (make-lsp-session) (make-lsp--client :server-id 'metals :multi-root t) root))
            (should (= start-count 1))))))

    (ert-deftest metals-gate-settings-registered ()
      (with-temp-buffer
        (insert-file-contents my/metals-gate-test-source)
        (let ((text (buffer-string)))
          (should (string-match-p "metals\\.defaultBspToBuildTool" text))
          (should (string-match-p "metals\\.autoImportBuilds" text))
          (should (string-match-p "\"off\"" text)))))

    (ert-deftest metals-gate-symlink-secret-not-read ()
      (my/with-metals-gate-test root
        (let ((secret (make-temp-file "metals-gate-secret-" nil nil "TOP-SECRET-VALUE\n")))
          (unwind-protect
              (progn
                (delete-file (expand-file-name "build.sbt" root))
                (make-symbolic-link secret (expand-file-name "build.sbt" root))
                (should-not (member (secure-hash 'sha256 "TOP-SECRET-VALUE\n")
                                     (mapcar #'cdr (my/metals-gate--fingerprint root))))
                (my/with-rmc-answers (list ?s ?c)
                  (should-error (my/metals-gate-check root) :type 'user-error))
                (with-current-buffer (get-buffer "*Metals build approval*")
                  (should-not (string-match-p "TOP-SECRET-VALUE" (buffer-string)))
                  (should (string-match-p "symlink" (buffer-string)))))
            (ignore-errors (delete-file secret))))))

    (ert-deftest metals-gate-symlinked-project-dir-not-traversed ()
      (my/with-metals-gate-test root
        (let ((outside (make-temp-file "metals-gate-outside-" t)))
          (unwind-protect
              (progn
                (with-temp-file (expand-file-name "evil.sbt" outside) (insert "evil\n"))
                (delete-directory (expand-file-name "project" root) t)
                (make-symbolic-link outside (expand-file-name "project" root))
                (should-not (cl-find-if (lambda (f) (string= (file-name-nondirectory f) "evil.sbt"))
                                         (my/metals-gate--files root))))
            (ignore-errors (delete-directory outside t))))))

    (ert-deftest metals-gate-symlink-target-change-changes-fingerprint ()
      (my/with-metals-gate-test root
        (let ((target-a (make-temp-file "metals-gate-target-a-"))
              (target-b (make-temp-file "metals-gate-target-b-")))
          (unwind-protect
              (progn
                (delete-file (expand-file-name "build.sbt" root))
                (make-symbolic-link target-a (expand-file-name "build.sbt" root))
                (let ((fp1 (my/metals-gate--fingerprint root)))
                  (delete-file (expand-file-name "build.sbt" root))
                  (make-symbolic-link target-b (expand-file-name "build.sbt" root))
                  (let ((fp2 (my/metals-gate--fingerprint root)))
                    (should-not (equal fp1 fp2)))))
            (ignore-errors (delete-file target-a))
            (ignore-errors (delete-file target-b))))))

    (ert-run-tests-batch-and-exit)
  '';
in
pkgs.runCommand "eca-metals-gate-test"
  {
    nativeBuildInputs = [ emacs ];
  }
  ''
    set -euo pipefail
    emacs --batch -Q -l ${testEl}
    touch "$out"
  ''
