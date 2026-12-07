_:
{
  order = 1218;
  elisp = ''
    ;;; Yaml
      ;; Ensure yaml-ts-mode is always enabled for YAML files
      (use-package yaml-ts-mode
        :ensure nil
        :mode (("\\.yml\\'" . yaml-ts-mode)
    	 ("\\.yaml\\'" . yaml-ts-mode)))
  '';
}
