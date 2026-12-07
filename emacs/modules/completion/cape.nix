_:
{
  order = 201;
  elisp = ''
    ;;; Cape
  ;; Completion At Point Extensions.
  (use-package cape
    :ensure t
    :after corfu
    :config
    ;; Add completion-at-point backends
    (add-to-list 'completion-at-point-functions
  		 (cape-capf-accept-all #'cape-dabbrev))
    (add-to-list 'completion-at-point-functions
  		 (cape-capf-accept-all #'cape-keyword))
    (add-to-list 'completion-at-point-functions #'cape-history)
    (add-to-list 'completion-at-point-functions #'cape-abbrev)
    (add-to-list 'completion-at-point-functions #'cape-file)
    (add-to-list 'completion-at-point-functions #'cape-elisp-block))
  '';
}
