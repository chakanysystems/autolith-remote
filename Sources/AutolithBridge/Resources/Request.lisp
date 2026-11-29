;; Evaluated as one lexical form through the world server's authenticated
;; management REPL (verified against Autolith 0.72). Sessions are the person's
;; channels in that world. No definitions or observer hooks are installed.
(let* ((request (json-decode __REQUEST_JSON__))
       (configuration (configuration-create :defer-provider-validation-p t))
       ;; The endpoint prints at most 256 KiB. One transcript page stays well
       ;; below that, measured as printed (see PRINTED-SIZE).
       (transcript-budget 200000)
       ;; Longer texts are clipped and marked "clipped"; there is no full-text fetch.
       (event-text-limit 12000)
       (tool-text-limit 2000))
  (labels
      ((fail (message)
         (error 'configuration-error :message message))
       (required (key)
         (let ((value (json-get request key)))
           (unless (non-empty-string-p value)
             (fail (format nil "Missing string ~A." key)))
           value))
       (keyword-text (value)
         (cond ((keywordp value) (string-downcase (symbol-name value)))
               ((stringp value) value)
               (t "")))
       (unix-time (time)
         (when (typep time '(integer 2208988800)) (- time 2208988800)))
       (world-entry ()
         (or (world-client-entry configuration)
             (fail "The Autolith world server is not running.")))
       (world-call (operation &optional arguments)
         (rest (world-terminal-query-record (world-entry) operation arguments)))
       (channel-call (identifier operation)
         (rest (world-terminal-query-record
                (world-terminal--find-record configuration identifier) operation)))
       (live-statuses ()
         (world-channel-statuses configuration))
       (live-status (identifier)
         (find identifier (live-statuses)
               :key (lambda (status) (getf status :session-id)) :test #'equal))
       (active-pathname (identifier)
         (conversation-storage-active-pathname
          (conversation-pathname-for-id configuration identifier)))
       (header (identifier)
         (let ((active (active-pathname identifier)))
           (and active (rest (ignore-errors (conversation-peek-header active))))))
       (updated-at (identifier)
         (let ((active (active-pathname identifier)))
           (or (and active (unix-time (file-write-date active))) 0)))
       (efforts (model)
         (coerce (configuration--reasoning-efforts-for (or model "")) 'vector))
       (live-json (fields)
         (let ((model (or (getf fields :model) "")))
           (json-object "id" (getf fields :session-id)
                        "pid" (getf fields :pid)
                        "title" (or (getf fields :conversation-title) "New session")
                        "state" (keyword-text (getf fields :state))
                        "workspace" (or (getf fields :cwd) "")
                        "model" model
                        "effort" (getf fields :reasoning-effort)
                        "supportedEfforts" (efforts model)
                        "permissions" (keyword-text (getf fields :permission-mode))
                        "queued" (or (getf fields :queued-input-count) 0)
                        "jobs" (or (getf fields :job-live-count) 0))))
       (stopped-json (identifier &optional channel)
         (let ((fields (header identifier)))
           (when (or fields channel)
             (let ((model (or (getf fields :model) "")))
               (json-object "id" identifier
                            "title" (or (getf fields :title)
                                        (and channel (channel-title channel))
                                        "Saved session")
                            "state" "stopped"
                            "workspace" (or (getf fields :directory) "")
                            "model" model
                            "effort" (getf fields :reasoning-effort)
                            "supportedEfforts" (efforts model)
                            "permissions" "ask" "queued" 0 "jobs" 0)))))
       (status-json (identifier &optional channel)
         (let ((live (live-status identifier)))
           (if live (live-json live) (stopped-json identifier channel))))
       (person-channels ()
         (let* ((world (world-load configuration))
                (person (world-human-participant world))
                (owner (and person (participant-identifier person))))
           (remove-if-not (lambda (channel)
                            (and (not (channel-inbox-p channel))
                                 (equal (channel-owner channel) owner)))
                          (world-channels world))))
       (sessions ()
         (let ((live (live-statuses)))
           (coerce
            (loop for channel in (person-channels)
                  for identifier = (channel-identifier channel)
                  for fields = (find identifier live
                                     :key (lambda (status) (getf status :session-id))
                                     :test #'equal)
                  for session = (if fields (live-json fields) (stopped-json identifier channel))
                  when session
                    do (setf (gethash "updatedAt" session) (updated-at identifier))
                    and collect session)
            'vector)))
       (clip (text limit)
         "Return TEXT cut to LIMIT characters, and whether it was cut."
         (if (> (length text) limit)
             (values (concatenate 'string (subseq text 0 limit) "
[truncated]")
                     t)
             (values text nil)))
       (event-json (record)
         (let* ((fields (rest record))
                (kind (or (getf fields :role) (first record)))
                (content (or (when (eq (first record) ':user-operation)
                               (format nil "~A~%~A" (getf fields :source) (getf fields :result)))
                             (getf fields :content) (getf fields :output)
                             (getf fields :arguments) (getf fields :message) "")))
           (multiple-value-bind (text clipped)
               (clip (if (stringp content)
                         content
                         (with-standard-io-syntax
                           (let ((*print-readably* nil))
                             (prin1-to-string content))))
                     ;; Tool traffic is bulky; keep room for more turns.
                     (if (member (first record) '(:tool-call :tool-result))
                         tool-text-limit
                         event-text-limit))
             (let ((event (json-object "id" (princ-to-string (getf fields :seq))
                                       "timestamp" (unix-time (getf fields :time))
                                       "role" (keyword-text kind)
                                       "tool" (princ-to-string (or (getf fields :tool) ""))
                                       "text" text)))
               (when clipped (setf (gethash "clipped" event) t))
               event))))
       (printed-size (event)
         "Octets EVENT adds to the printed reply: its UTF-8 JSON, one escape
per quote or backslash when printed as a Lisp string, and a separator."
         (let ((json (json-encode event)))
           (+ (length (sb-ext:string-to-octets json :external-format :utf-8))
              (count-if (lambda (character) (member character '(#\" #\\))) json)
              1)))
       (shown-record-p (projected)
         (member (first projected) '(:message :assistant :tool-call :tool-result :user-operation :error)))
       (conversation (identifier)
         (unless (active-pathname identifier)
           (fail "Conversation no longer exists."))
         (conversation-replay-load configuration identifier))
       (transcript-source ()
         (let* ((identifier (required "id"))
                (active (active-pathname identifier))
                (status (status-json identifier)))
           (unless status (fail "Conversation no longer exists."))
           (json-object
            "status" status
            "files" (coerce (when active
                              (mapcar #'namestring
                                      (conversation-storage-pathnames
                                       (conversation-pathname-for-id configuration identifier))))
                            'vector)
            "context" (coerce (mapcar (lambda (operation)
                                       (format nil "~D:~(~A~)" (getf (rest operation) :seq)
                                               (getf (rest operation) :status)))
                                     (pending-operations identifier))
                             'vector))))
       (pending-operations (identifier)
         ;; Before its first prompt persists, a channel keeps Lisp results only
         ;; in its host, as the terminal shows them.
         (let ((application (and (null (active-pathname identifier))
                                 (hosted-application identifier))))
           (and application
                (ignore-errors
                 (conversation-user-operation-snapshot (application-conversation application))))))
       (transcript ()
         ;; One page: the oldest shown events after the cursor that fit the
         ;; budget. "more" asks the caller to continue after the last id.
         (let ((identifier (required "id"))
               (after (or (json-get request "after") 0))
               (kept nil)
               (size 0)
               (more nil))
           (unless (typep after '(integer 0))
             (fail "after must be a nonnegative integer."))
           ;; A channel that has not persisted its first message has no history yet.
           (when (or (active-pathname identifier) (not (live-status identifier)))
             (block collect
               (conversation-replay--map-records
                (conversation identifier)
                (lambda (record)
                  (when (> (or (getf (rest record) :seq) 0) after)
                    (let ((projected (conversation-replay-project-record record)))
                      (when (and projected (shown-record-p projected))
                        (let* ((event (event-json projected))
                               (cost (printed-size event)))
                          ;; A page always holds at least one event.
                          (when (and kept (> (+ size cost) transcript-budget))
                            (setf more t)
                            (return-from collect))
                          (incf size cost)
                          (push event kept)))))))))
           ;; Unpersisted Lisp results: the newest that fit, after any history.
           (when (zerop after)
             (let ((pending nil))
               (dolist (operation (reverse (pending-operations identifier)))
                 (let ((event (event-json operation)))
                   (setf (gethash "id" event)
                         (format nil "operation-~D" (getf (rest operation) :seq)))
                   (when (> (incf size (printed-size event)) transcript-budget)
                     (return))
                   (push event pending)))
               (setf kept (revappend pending kept))))
           (json-object "events" (coerce (nreverse kept) 'vector)
                        "more" (if more t :json-false)
                        "replaceEvents" (if (zerop after) t :json-false))))
       (some-application ()
         ;; The evaluator thread has no application; borrow a channel's.
         (dolist (thread (sb-thread:list-all-threads))
           (let ((value (ignore-errors
                         (sb-thread::symbol-value-in-thread '*active-application* thread nil))))
             (when (typep value 'application) (return value)))))
       (hosted-application (identifier)
         (let* ((application (some-application))
                (server (and application (application-world-server application)))
                (host (and server
                           (find identifier (world-server--hosts server)
                                 :key #'world-host-channel :test #'equal))))
           (and host (eq (world-host-health host) ':ready) (world-host-application host))))
       (world-channel-p (identifier)
         (let ((channel (ignore-errors
                         (world-channel-designated (world-load configuration) configuration
                                                   identifier :error-p nil))))
           (and channel (equal (channel-identifier channel) identifier))))
       (tell (identifier text images)
         ;; IMAGES are local photo files the bridge wrote; Autolith copies them
         ;; into its own store before this returns.
         (when (and (input-lisp-p text) (application-lisp-input-incomplete-p text))
           (fail "The Lisp form is incomplete. Finish it before sending."))
         (when (and images (input-lisp-p text))
           (fail "Photos go with a message, not with Lisp."))
         (cond ((and images (world-channel-p identifier))
                ;; WORLD-SERVER-TELL takes text only, so send the person's
                ;; message with its photos as it would.
                (let ((person (or (world-human-participant (world-load configuration))
                                  (fail "No person is in the world yet."))))
                  (world-message-send configuration
                                      :sender  (participant-identifier person)
                                      :channel identifier
                                      :text    text
                                      :images  images)))
               ((world-channel-p identifier)
                ;; WORLD-SERVER-TELL evaluates Lisp in the channel's host and
                ;; delivers prose as the person's durable message.
                (world-call ':tell (list :channel identifier :text text)))
               (t
                ;; A fresh channel enters the world store with its first message,
                ;; so submit to its host as WORLD-SERVER-TELL does for Lisp. That
                ;; also calls the input controller from another thread, the
                ;; server's dispatch thread. Queued input names its images and
                ;; reads them later, so copy the photos into Autolith's image
                ;; store first, as WORLD-MESSAGE-SEND does.
                (let ((application (or (hosted-application identifier)
                                       (fail "The session is not running.")))
                      (stored (mapcar (lambda (image)
                                        (image-attachment-pathname
                                         (image-input-prepare
                                          (image-input-validate-pathname image)
                                          (merge-pathnames "world/images/"
                                                           (config :data-root configuration)))))
                                      images)))
                  (application-world-terminal-resume application)
                  (application-input-controller--handle-submission
                   (application-input-controller application)
                   (if (input-lisp-p text)
                       text
                       (user-message-input-create :text text :image-pathnames stored))
                   :interactive-p nil)))))
       (configured-model-items ()
         ;; The model picker's offer: credentialed providers and the configured one.
         (let ((current (ignore-errors (configuration-model-registration configuration))))
           (loop for registration in (provider-registrations)
                 when (or (eq registration current)
                          (eq (provider-credential-status configuration registration :refresh-p nil)
                              ':available))
                   append (loop for metadata in (provider-registration-models registration)
                                collect (list :name (provider-model-selection-id
                                                     (provider-model-name metadata) registration)
                                              :group (provider-registration-name registration)
                                              :description (or (provider-model-description metadata) ""))))))
       (catalog ()
         ;; Prefer the requested channel's application, then any hosted one.
         ;; Without one, list configured models and no operation completions.
         (let* ((identifier (json-get request "id"))
                (application (or (and (non-empty-string-p identifier) (hosted-application identifier))
                                 (some-application))))
           (json-object
            "models" (coerce (mapcar (lambda (item)
                                       (json-object "id" (getf item :name)
                                                    "provider" (getf item :group)
                                                    "description" (getf item :description)))
                                     (if application
                                         (application--model-items application)
                                         (configured-model-items)))
                             'vector)
            "completions"
            (coerce (mapcar (lambda (item)
                              (json-object "name" (getf item :name)
                                           "hint" (or (getf item :argument) "")
                                           "description" (getf item :description)))
                            (append (and application (application-operation-completion-entries application))
                                    (let ((entries nil))
                                      (do-external-symbols (symbol (find-package '#:cl) entries)
                                        (when (fboundp symbol)
                                          (push (list :name (format nil "(~(~A~)" symbol)
                                                      :argument "" :description "Common Lisp")
                                                entries))))))
                    'vector))))
       (permission-mode ()
         (let ((mode (or (json-get request "permissions") "ask")))
           (or (cdr (assoc mode '(("ask" . :ask) ("auto" . :auto)
                                  ("sandbox" . :sandboxed) ("sandboxed" . :sandboxed)
                                  ("full" . :full-access) ("full-access" . :full-access))
                           :test #'equal))
               (fail "Invalid permission mode."))))
       (open-channel (resume-p)
         (let ((mode (permission-mode)))
           (if resume-p
               (let ((identifier (required "id")))
                 (unless (active-pathname identifier) (fail "Conversation no longer exists."))
                 (getf (world-call ':open (list :channel identifier :permission-mode mode))
                       :session-id))
               (let ((directory (uiop:ensure-directory-pathname (required "workspace"))))
                 (unless (uiop:directory-exists-p directory)
                   (fail "Workspace directory does not exist."))
                 (getf (world-call ':open (list :directory (namestring (truename directory))
                                                :new-p t :permission-mode mode))
                       :session-id))))))
    (json-encode
     (handler-case
       (let ((operation (required "operation")))
         (cond
           ((string= operation "identity")
            (let ((pid (getf (rest (rest (world-entry))) :pid)))
              (unless (integerp pid)
                (fail "The world endpoint record names no process."))
              (json-object "id" (format nil "world-~D" pid))))
           ((string= operation "list") (json-object "sessions" (sessions)))
           ((string= operation "transcript") (transcript))
           ((string= operation "transcript-source") (transcript-source))
           ((string= operation "catalog") (catalog))
           ((string= operation "create") (json-object "id" (open-channel nil)))
           ((string= operation "resume") (json-object "id" (open-channel t)))
           ((string= operation "delete")
            (let ((identifier (required "id")))
              (when (live-status identifier)
                (fail "Stop the session before deleting it."))
              ;; Removal takes the channel's lease, so a host started after the
              ;; check makes it fail rather than lose live work.
              (channel-remove configuration (list identifier) :tool-name "autolith-bridge")
              (json-object "ok" t)))
           ((string= operation "tell")
            (let ((images (coerce (or (json-get request "images") #()) 'list))
                  (message (or (json-get request "message") "")))
              (unless (and (stringp message) (every #'stringp images)
                           (or images (non-empty-string-p message)))
                (fail "Missing string message."))
              (tell (required "id") message images))
            (json-object "ok" t))
           ((string= operation "pause")
            (channel-call (required "id") ':pause)
            (json-object "ok" t))
           ((member operation '("kill" "stop-idle") :test #'string=)
            (world-call ':close (list :channel (required "id")
                                      :unattached-only-p (string= operation "stop-idle")))
            (json-object "ok" t))
           (t (fail "Unsupported companion operation."))))
       ;; Report failures as data; the endpoint would print the condition unreadably.
       (error (condition) (json-object "error" (princ-to-string condition)))))))
