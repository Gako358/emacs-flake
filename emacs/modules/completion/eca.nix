_: {
  order = 204;
  elisp = ''
      ;;; Eca
    (defun my/load-env-file (file)
      "Load KEY=VALUE pairs from FILE into Emacs's process environment."
      (when (file-readable-p file)
        (with-temp-buffer
    	(insert-file-contents file)
    	(goto-char (point-min))
    	(while (not (eobp))
    	(let ((line (string-trim
    		     (buffer-substring-no-properties
    		      (line-beginning-position)
    		      (line-end-position)))))
    	  (unless (or (string-empty-p line)
    		      (string-prefix-p "#" line))
    	    (when (string-prefix-p "export " line)
    	      (setq line (substring line 7)))
    	    (when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" line)
    	      (let ((key (string-trim (match-string 1 line)))
    		    (val (string-trim (match-string 2 line))))
    		(when (and (>= (length val) 2)
    			   (or (and (string-prefix-p "\"" val)
    				    (string-suffix-p "\"" val))
    			       (and (string-prefix-p "'" val)
    				    (string-suffix-p "'" val))))
    		  (setq val (substring val 1 -1)))
    		(setenv key val)))))
    	(forward-line 1)))))

    (defconst my/eca-private-routing-prompts
      '(("lead" . "Use the private Anthropic model profile for this entire task.

Keep designer-created Org plan-state updates with lead using its permitted edit_file tool; do not delegate them to a specialist or ask the user to select a writer.

Spawn one implementor per ready task concurrently with the skills its owned paths need. In the same parallel message, spawn one paired verifier per implementor task; it starts as soon as its implementor posts done on the coordination channel. Spawn the integrated verifier, reviewer, and security together only after every task's verifier has passed.

When spawning normal agents, explicitly override their configured model and variant as follows:
- architect: anthropic/claude-opus-5-5, high
- reviewer, refactorer: anthropic/claude-opus-5-5
- implementor, security: anthropic/claude-sonnet-5
- remediator: anthropic/claude-opus-5-5, high
- explorer, researcher, verifier, summary, docs: anthropic/claude-haiku-4-5-20251001

Do not substitute another model if one is unavailable.

Task: ")
        ("remediator" . "Use the private Anthropic model profile for this entire task.

Task: ")
        ("prreview" . "Use the private Anthropic model profile for this entire task.

When spawning review agents, explicitly override their configured model and variant as follows:
- researcher, verifier: anthropic/claude-haiku-4-5-20251001
- reviewer: anthropic/claude-opus-5-5
- security: anthropic/claude-sonnet-5

Do not substitute another model if one is unavailable.

Task: ")
        ("watcher" . "Use the private Anthropic model profile for this entire task.

When spawning review agents, explicitly override their configured model and variant as follows:
- reviewer: anthropic/claude-opus-5-5
- security: anthropic/claude-sonnet-5

Do not substitute another model if one is unavailable.

Task: ")
        ("designer" . "Use the private Anthropic model profile for this entire task.

When spawning planning agents, explicitly override their configured model and variant as follows:
- architect: anthropic/claude-opus-5-5, high
- explorer, researcher, verifier: anthropic/claude-haiku-4-5-20251001

Do not substitute another model if one is unavailable.

Task: ")
        ("debug" . "Use the private Anthropic model profile for this entire task.

When spawning researcher or verifier, explicitly override its configured model with anthropic/claude-haiku-4-5-20251001. Do not substitute another model if it is unavailable.

Task: ")
        ("solo" . "Use the private Anthropic model profile for this entire task.

Task: ")
        ("docs" . "Use the private Anthropic profile with anthropic/claude-haiku-4-5-20251001 and no model substitution.

Task: ")
        ("version" . "Use the private Anthropic model profile for this entire task.

When spawning normal agents, explicitly override their configured model and variant as follows:
- researcher: anthropic/claude-haiku-4-5-20251001
- architect: anthropic/claude-opus-5-5, high
- reviewer: anthropic/claude-opus-5-5
- security: anthropic/claude-sonnet-5

Do not substitute another model if one is unavailable.

Task: ")))

    (defconst my/eca-combined-routing-prompts
      '(("lead" . "Use the combined model profile for this entire task.

Keep designer-created Org plan-state updates with lead using its permitted edit_file tool; do not delegate them to a specialist or ask the user to select a writer.

Spawn one implementor per ready task concurrently with the skills its owned paths need. In the same parallel message, spawn one paired verifier per implementor task; it starts as soon as its implementor posts done on the coordination channel. Spawn the integrated verifier, reviewer, and security together only after every task's verifier has passed.

When spawning normal agents, explicitly override their configured model and variant as follows:
- architect: anthropic/claude-opus-5-5, high
- reviewer: anthropic/claude-opus-5-5
- remediator: anthropic/claude-opus-5-5, high
- security: anthropic/claude-sonnet-5
- refactorer: github-copilot/gemini-4-hydrogen
- implementor: github-copilot/gpt-5.3-codex
- explorer, researcher, verifier: github-copilot/gemini-4-neon
- summary, docs: github-copilot/gemini-4-neon

Do not substitute another model if one is unavailable.

Task: ")
        ("remediator" . "Use the combined model profile for this entire task.

Task: ")
        ("prreview" . "Use the combined model profile for this entire task.

When spawning review agents, explicitly override their configured model and variant as follows:
- researcher, verifier: github-copilot/gemini-4-neon
- reviewer: anthropic/claude-opus-5-5
- security: anthropic/claude-sonnet-5

Do not substitute another model if one is unavailable.

Task: ")
        ("watcher" . "Use the combined model profile for this entire task.

When spawning review agents, explicitly override their configured model and variant as follows:
- reviewer: anthropic/claude-opus-5-5
- security: anthropic/claude-sonnet-5

Do not substitute another model if one is unavailable.

Task: ")
        ("designer" . "Use the combined model profile for this entire task.

When spawning planning agents, explicitly override their configured model and variant as follows:
- architect: anthropic/claude-opus-5-5, high
- explorer, researcher, verifier: github-copilot/gemini-4-neon

Do not substitute another model if one is unavailable.

Task: ")
        ("debug" . "Use the combined model profile for this entire task.

When spawning researcher or verifier, explicitly override its configured model with github-copilot/gemini-4-neon. Do not substitute another model if it is unavailable.

Task: ")
        ("solo" . "Use the combined model profile for this entire task.

Task: ")
        ("docs" . "Use the combined model profile with github-copilot/gemini-4-neon and no model substitution.

Task: ")
        ("version" . "Use the combined model profile for this entire task.

When spawning normal agents, explicitly override their configured model and variant as follows:
- researcher: github-copilot/gemini-4-neon
- architect: anthropic/claude-opus-5-5, high
- reviewer: anthropic/claude-opus-5-5
- security: anthropic/claude-sonnet-5

Do not substitute another model if one is unavailable.

Task: ")))

    (defun my/eca--new-agent-chat (agent model variant prompt)
      "Open a new AGENT chat using MODEL, VARIANT, and initial PROMPT."
      (let ((session (eca-session)))
        (unless session
          (user-error "Start ECA for this workspace with SPC e e first"))
        (eca-assert-session-running session)
        (eca-chat--new-chat session)
        (with-current-buffer (eca-chat--get-last-buffer session)
          (setq-local eca-chat-custom-agent agent)
          (setq-local eca-chat-custom-model model)
          (setq-local eca-chat--selected-model nil)
          (setq-local eca-chat--selected-variant variant)
          (when prompt
            (eca-chat--set-prompt prompt)))))

    (defun my/eca-github-lead-chat ()
      "Open a new Lead chat using its configured GitHub model profile."
      (interactive)
      (my/eca--new-agent-chat "lead" nil nil nil))

    (defun my/eca-private-chat (agent)
      "Open a new private Anthropic chat using AGENT."
      (interactive
       (list (completing-read
              "Private agent: "
              (mapcar #'car my/eca-private-routing-prompts)
              nil t nil nil "lead")))
      (if (equal agent "docs")
          (my/eca--new-agent-chat
           "docs"
           "anthropic/claude-haiku-4-5-20251001"
           nil
           (alist-get agent my/eca-private-routing-prompts nil nil #'equal))
        (my/eca--new-agent-chat
         agent
         "anthropic/claude-opus-5-5"
         (unless (equal agent "solo") "high")
         (alist-get agent my/eca-private-routing-prompts nil nil #'equal))))

    (defun my/eca-combined-chat (agent)
      "Open a new AGENT chat with explicit GitHub and Anthropic model routing."
      (interactive
       (list (completing-read
              "Combined agent: "
              (mapcar #'car my/eca-combined-routing-prompts)
              nil t nil nil "lead")))
      (my/eca--new-agent-chat
       agent
       (cond ((equal agent "remediator") "anthropic/claude-opus-5-5")
             ((equal agent "docs") "github-copilot/gemini-4-neon")
             (t "github-copilot/gemini-4-hydrogen"))
       (unless (member agent '("solo" "docs")) "high")
       (alist-get agent my/eca-combined-routing-prompts nil nil #'equal)))

    (defun my/eca-kill-chats (buffers)
      "Kill ECA chat BUFFERS chosen from all sessions."
      (interactive
       (let* ((chats (seq-filter
                      (lambda (buffer)
                        (eq (buffer-local-value 'major-mode buffer) 'eca-chat-mode))
                      (buffer-list)))
              (completion-extra-properties
               (list :annotation-function
                     (lambda (name)
                       (when-let* ((buffer (get-buffer name)))
                         (concat "  " (with-current-buffer buffer
                                        (substring-no-properties (eca-chat-title)))))))))
         (unless chats
           (user-error "No ECA chat buffers open"))
         (let ((choices (completing-read-multiple
                         "Kill ECA chats: "
                         (cons "*all*" (mapcar #'buffer-name chats))
                         nil t)))
           (list (if (member "*all*" choices)
                     chats
                   (mapcar #'get-buffer choices))))))
      ;; eca-chat--on-buffer-killed only unregisters the chat from its
      ;; session when this-command is a kill command or an eca- command.
      (let ((this-command #'kill-buffer))
        (mapc #'kill-buffer buffers)))

    (defvar my/eca-jail-launcher nil
      "Absolute path to eca-jail-launch, or nil when the jail is not managed.")

    (defvar my/eca-jail-bypass nil
      "Non-nil while `my/eca-unjailed' is starting ECA without the jail.")
    (put 'my/eca-jail-bypass 'risky-local-variable t)

    (defvar my/eca-unjailed-roots nil
      "Workspace roots of sessions started unjailed by `my/eca-unjailed'.")

    (defun my/eca-jail-wrap-command (command roots)
      "Wrap COMMAND to start ECA for ROOTS inside the jail launcher.
Bypassed only while the default value of `my/eca-jail-bypass' is non-nil."
      (cond
       ((null my/eca-jail-launcher) command)
       ((default-value 'my/eca-jail-bypass)
        (dolist (root roots)
          (unless (member root my/eca-unjailed-roots)
            (push root my/eca-unjailed-roots)))
        command)
       (t
        (when (or (file-remote-p default-directory)
                  (seq-some #'file-remote-p roots))
          (user-error "ECA jail does not support remote workspaces"))
        (with-temp-buffer
          (let ((status (apply #'call-process my/eca-jail-launcher nil '(t t) nil
                                "--check"
                                (mapcan (lambda (r) (list "--root" r)) roots))))
            (unless (zerop status)
              (user-error "ECA jail refused to start: %s" (string-trim (buffer-string))))))
        (append (list my/eca-jail-launcher)
                (mapcan (lambda (r) (list "--root" r)) roots)
                (list "--")
                command))))

    (defun my/eca-unjailed ()
      "Start ECA for the current project without the jail, once confirmed."
      (interactive)
      (when (null my/eca-jail-launcher)
        (user-error "ECA jail is not enabled"))
      (require 'eca)
      (when (eca-session)
        (user-error "Stop the running ECA session for this project first"))
      (let ((root (directory-file-name (expand-file-name (funcall eca-find-root-for-buffer-function)))))
        (if (not (yes-or-no-p (format "Start ECA for %s WITHOUT the jail? Agents get your full access. " root)))
            (message "ECA unjailed start cancelled")
          (when (local-variable-p 'my/eca-jail-bypass)
            (kill-local-variable 'my/eca-jail-bypass))
          (let ((my/eca-jail-bypass t))
            (eca))
          (unless (member root my/eca-unjailed-roots)
            (message "ECA started jailed; stop it and retry")))))

    (defun my/eca--forget-unjailed (session)
      "Remove SESSION's workspace folders from `my/eca-unjailed-roots'."
      (setq my/eca-unjailed-roots
            (seq-difference my/eca-unjailed-roots (eca--session-workspace-folders session))))
    (add-hook 'eca-session-deleting-functions #'my/eca--forget-unjailed)

    (defun my/eca-unjailed-p ()
      "Return non-nil when the ECA session for the current buffer is unjailed."
      (and my/eca-unjailed-roots
           (fboundp 'eca-session)
           (when-let* ((session (eca-session)))
             (seq-intersection (eca--session-workspace-folders session) my/eca-unjailed-roots))))

    (defconst my/eca-unjailed-mode-line-segment
      '(:eval (when (my/eca-unjailed-p)
                (propertize " UNJAILED " 'face 'error))))
    (add-to-list 'global-mode-string my/eca-unjailed-mode-line-segment)
    (add-hook 'eca-chat-mode-hook
              (lambda ()
                (unless (listp header-line-format)
                  (setq-local header-line-format (list header-line-format)))
                (add-to-list 'header-line-format my/eca-unjailed-mode-line-segment)))

    (use-package eca
      :ensure t
      :defer t
      :custom
      (eca-chat-use-side-window t)
      (eca-chat-window-side 'right)
      (eca-chat-window-width 0.4)
      (eca-worktree-mode 'isolated)
      ;; Focus the chat window when it opens
      (eca-chat-focus-on-open t)
      ;; Automatically include repomap context for better code awareness
      (eca-chat-auto-add-repomap t)
      (eca-process-wrapper-function #'my/eca-jail-wrap-command)

      :init
      (with-eval-after-load 'evil-leader
        (evil-leader/set-key
          ;; Session management
          "ee"  'eca                         ; Start ECA session + open chat
          "eE"  'my/eca-unjailed             ; Start an unjailed ECA session
          "eg"  'my/eca-github-lead-chat     ; New GitHub Lead chat
          "ep"  'my/eca-private-chat         ; New private Anthropic agent chat
          "eb"  'my/eca-combined-chat        ; New combined GitHub/Anthropic agent chat
          "es"  'eca-stop                    ; Stop ECA session
          "eR"  'eca-restart                 ; Restart ECA session
          "eS"  'eca-settings               ; Open settings panel (MCP, etc.)
          ;; Chat
          "ew"  'eca-chat-toggle-window      ; Toggle chat window
          "en"  'eca-chat-new                ; Start a new chat
          "ef"  'eca-chat-select             ; Switch between chats
          "er"  'eca-chat-rename             ; Rename current chat
          "ec"  'eca-chat-clear              ; Clear chat messages
          "ek"  'my/eca-kill-chats           ; Kill chosen chat buffers (all sessions)
          "eK"  'eca-chat-reset              ; Delete chat and start fresh
          ;; Model and agent
          "em"  'eca-chat-select-model       ; Change model
          "ea"  'eca-chat-select-agent       ; Change agent
          "eA"  'eca-chat-cycle-agent        ; Cycle to next agent
          ;; Context
          "e@"  'eca-chat-add-context-to-user-prompt  ; Add file/dir context
          ;; Tool call approval
          "ey"  'eca-chat-tool-call-accept-all          ; Accept all tool calls
          "eY"  'eca-chat-tool-call-accept-all-and-remember ; Accept and remember
          "ej"  'eca-chat-tool-call-reject-next))       ; Reject next tool call

      :config
      ;; Load API keys from .env before ECA spawns its subprocess
      (my/load-env-file (expand-file-name "~/Sources/agentx/azure/.env"))
      (when my/eca-jail-launcher (setq eca-send-process-id nil))

      ;; eca-chat-exit's own cleanup matches "<eca-chat:", but buffers are
      ;; named "<eca-chat[workspace]:...>", so closed chats never get killed.
      (defun my/eca-kill-closed-chat-buffers (&rest _)
        (dolist (buffer (buffer-list))
          (when (and (eq (buffer-local-value 'major-mode buffer) 'eca-chat-mode)
                     (buffer-local-value 'eca-chat--closed buffer))
            (kill-buffer buffer))))
      (advice-add 'eca-chat-exit :after #'my/eca-kill-closed-chat-buffers))
  '';
}
