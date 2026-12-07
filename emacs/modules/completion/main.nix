_:
{
  order = 200;
  elisp = ''
    ;;; Completion
  ;; Enable indentation and completion with the TAB key.
  (setq tab-always-indent 'complete)

  ;; Cycle with the TAB key if there are only few candidates.
  (setq completion-cycle-threshold 3)

  ;; No plain word list on NixOS for ispell to complete from.
  (setq text-mode-ispell-word-completion nil)

  (use-package dabbrev
    :ensure nil
    :commands dabbrev-capf
    :custom
    (dabbrev-case-replace nil)
    :init
    (add-hook 'completion-at-point-functions #'dabbrev-capf t))

  (use-package completion-preview
    :ensure nil
    :hook (after-init . global-completion-preview-mode)
    :bind (:map completion-preview-active-mode-map
                ("M-n" . completion-preview-next-candidate)
                ("M-p" . completion-preview-prev-candidate))
    :config
    (add-to-list 'completion-preview-commands #'evil-delete-backward-char-and-join))
  '';
}
