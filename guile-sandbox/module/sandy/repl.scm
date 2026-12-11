;;; (sandy repl) --- a REPL meant to be exposed to untrusted users

;;;; Copyright (C) 2023, 2026 Michael L. Gran
;;;;
;;;; This library is free software; you can redistribute it and/or
;;;; modify it under the terms of the GNU Lesser General Public
;;;; License as published by the Free Software Foundation; either
;;;; version 3 of the License, or (at your option) any later version.
;;;;
;;;; This library is distributed in the hope that it will be useful,
;;;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;;;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
;;;; Lesser General Public License for more details.

;;; Commentary:
;;;
;;; Every phase of the read-eval-print loop that touches guest-controlled
;;; data is bounded:
;;;
;;;  read   input is taken a line at a time; any line holding a
;;;         character a terminal should not send (controls other than
;;;         TAB and LF, other line endings, unassigned code points) is
;;;         rejected.  At most MAX-INPUT characters may be pending, and
;;;         parsing runs under an allocation limit (which also bounds
;;;         reader recursion); `#.' read-time evaluation is off.
;;;  eval   in the session's sandbox module, under a wall-clock time
;;;         limit and an allocation limit.  The guest's current input
;;;         port is an empty string, so it cannot consume REPL input.
;;;  print  results and error messages are rendered into a port that
;;;         stops after MAX-OUTPUT characters, under the same limits,
;;;         so huge or circular values cannot hang the host.
;;;
;;; Resource limits here are best effort: a single primitive written in
;;; C (bignum arithmetic, a giant `make-vector') cannot be interrupted.
;;; The launcher (bin/guile-sandbox) adds hard process-level limits.
;;;
;;; Code:

(define-module (sandy repl)
  #:use-module (sandy bindings)
  #:use-module (ice-9 sandbox)
  #:use-module (ice-9 getopt-long)
  #:use-module (ice-9 match)
  #:use-module ((srfi srfi-1) #:select (remove))
  #:use-module (ice-9 textual-ports)
  #:export (run-sandbox-repl
            sandbox-transcript
            main))

;;; Truncating output

(define (render obj writer max-chars time-limit allocation-limit)
  "Return the text WRITER produces for OBJ, cut off after MAX-CHARS
characters.  WRITER is called as (WRITER OBJ PORT) under the limits."
  (let ((out (open-output-string))
        (room max-chars)
        (tag (make-prompt-tag "render")))
    ;; Keep what fits in ROOM, then abort to TAG: stopping early (not
    ;; just discarding) is what bounds circular or endless output.
    (define (emit str)
      (let ((len (string-length str)))
        (if (<= len room)
            (begin (display str out) (set! room (- room len)))
            (begin
              (display (substring str 0 room) out)
              (abort-to-prompt tag)))))
    ;; Soft-port slots: write-char, write-string, flush, read, close.
    ;; Unbuffered, so EMIT can cut off at exactly MAX-CHARS.
    (define port
      (let ((p (make-soft-port (vector (lambda (c) (emit (string c)))
                                       emit #f #f #f)
                               "w")))
        (setvbuf p 'none)
        p))
    ;; The prompt handles truncation and `catch' handles limits or
    ;; errors while printing; either way the caller gets a string.
    (catch #t
      (lambda ()
        (call-with-prompt tag
          (lambda ()
            (call-with-time-and-allocation-limits
             time-limit allocation-limit
             (lambda () (writer obj port)))
            (get-output-string out))
          (lambda (k)
            (string-append (get-output-string out) " ...[output truncated]"))))
      (lambda (key . args)
        ;; Ctrl-C can land while printing; let the REPL report it.
        (when (eq? key 'sandy-interrupt)
          (apply throw key args))
        (string-append (get-output-string out)
                       (if (eq? key 'limit-exceeded)
                           " ...[printing stopped: limit exceeded]"
                           " ...[unprintable]"))))))

(define (make-capped-output-port target max-chars)
  "Return an output port that forwards to TARGET until MAX-CHARS
characters have been written, then prints a one-time notice to TARGET
and silently drops the rest.  Guest `display'/`write'/`format' output
goes through this, so a flood such as (let loop () (display \"x\") (loop))
cannot stream unbounded data to the client; `render' separately bounds
the printed return value.  The cap is per port, so the caller makes a
fresh one for each evaluation."
  (let ((room max-chars)
        (capped? #f))
    (define (announce-cap)
      ;; Start the notice on its own line so it is not glued to guest
      ;; output, and flush so the client sees it immediately.
      (unless (zero? (port-column target)) (newline target))
      (format target ";;; ...[output truncated: ~a-character limit reached]~%"
              max-chars)
      (force-output target))
    (define (emit str)
      (cond
       (capped? *unspecified*)            ; already over the limit: drop
       ((<= (string-length str) room)
        (display str target)
        (set! room (- room (string-length str))))
       (else
        ;; Write the part that still fits, then cap and announce once.
        (when (positive? room)
          (display (substring str 0 room) target)
          (set! room 0))
        (set! capped? #t)
        (announce-cap))))
    ;; Flush TARGET only while it is open: this soft port can outlive it
    ;; (a test's string port is closed before this port is finalized),
    ;; and `force-output' on a closed port would error.
    (define (flush-target)
      (unless (port-closed? target) (force-output target)))
    (let ((p (make-soft-port
              ;; write-char, write-string, flush, read (none), close.
              (vector (lambda (c) (emit (string c)))
                      emit
                      flush-target
                      #f
                      flush-target)
              "w")))
      (setvbuf p 'none)
      p)))

;;; Error messages

(define (write-error port key args)
  ;; Short wording for the sandbox's own limit errors, Guile's standard
  ;; formatting otherwise.  Always called inside `render'.
  (match (cons key args)
    (('limit-exceeded _ (? string? msg) . _)
     (format port ";;; ~a; evaluation abandoned.~%" msg))
    (('out-of-memory . _)
     (format port ";;; Out of memory; evaluation abandoned.~%"))
    ((_ subr (? string? msg) (? list? margs) rest)
     ;; The (subr message args rest) convention of scm-error.
     (display-error #f port subr msg margs rest))
    (_
     (print-exception port #f key args))))

;;; Bounded reading
;;;
;;; Input is collected a line at a time into a buffer of pending text,
;;; and expressions are parsed out of that buffer.  The REPL never sits
;;; in a blocking read on the terminal: it waits with `select', which a
;;; signal interrupts, and then takes only characters already available.
;;; Guile does not run signal handlers while a port operation is blocked,
;;; so otherwise Ctrl-C and the idle alarm would wait for the next line
;;; of input, and then throw that line away.

(define (wait-for-input port)
  "Block until PORT has input or is at end of file, in a way that signal
handlers can interrupt."
  (when (and (file-port? port)          ; string ports never block
             (not (char-ready? port)))  ; buffered input is ready now
    ;; `select' lists PORT once it is readable, which includes end of
    ;; file.  A signal makes it return early with nothing listed (or
    ;; raise EINTR); the signal's handler runs then, and we wait again.
    (let ((ready (catch 'system-error
                   (lambda () (car (select (list port) '() '())))
                   (const '()))))
      (when (null? ready)
        (wait-for-input port)))))

;; What a terminal can legitimately send us.  ttyd delivers Enter as CR
;; and the pty's line discipline turns it into LF, so LF is the only
;; line ending; CR, VT, FF, NEL (U+0085), LS (U+2028) and PS (U+2029)
;; are refused, as are every other C0 control, DEL and all C1 controls.
;; Characters with no Unicode assignment are refused, and so is U+FFFD,
;; which is what invalid UTF-8 from the terminal decodes to.
(define (permitted-input-char? c)
  ;; A predicate rather than a precomputed char-set: subtracting from
  ;; `char-set:designated' takes about a second per operation, which
  ;; every session would pay at startup.
  (let ((n (char->integer c)))
    (or (char=? c #\tab)
        (char=? c #\newline)
        (and (>= n #x20)                        ; C0 controls
             (not (= n #x7F))                   ; DEL
             (not (<= #x80 n #x9F))             ; C1, incl. NEL
             (not (memv n '(#x2028 #x2029 #xFFFD)))
             (char-set-contains? char-set:designated c)))))

(define (describe-rejected-char c)
  "Name C for an `input rejected' message, e.g. \"U+001B (escape ...)\"."
  (let ((n (char->integer c)))
    (string-append
     "U+" (string-pad (string-upcase (number->string n 16)) 4 #\0)
     (cond
      ((assv n '((#x0D . " (carriage return)")
                 (#x0B . " (vertical tab)")
                 (#x0C . " (form feed)")
                 (#x1B . " (escape; arrow and function keys are not supported)")
                 (#x7F . " (delete)")
                 (#x85 . " (next line)")
                 (#x2028 . " (line separator)")
                 (#x2029 . " (paragraph separator)")
                 (#xFFFD . " (invalid UTF-8, or a replacement character)")))
       => cdr)
      ((< n #x20) " (control character)")
      ((<= #x80 n #x9F) " (C1 control character)")
      ((not (char-set-contains? char-set:designated c)) " (unassigned code point)")
      (else "")))))

(define (discard-rest-of-line port)
  "Read and drop characters up to and including the next newline."
  (let loop ()
    (wait-for-input port)
    (let ((c (read-char port)))
      (unless (or (eof-object? c) (char=? c #\newline))
        (loop)))))

(define (read-line-bounded port limit)
  "Read one line from PORT, newline included, waiting interruptibly.
Return the EOF object at end of file.  A line with a character failing
`permitted-input-char?' throws `sandy-bad-input' with that character, and one
longer than LIMIT characters throws `sandy-input-too-long'; either way
the whole line is consumed first, so its rest is not read as new input."
  (let loop ((chars '()) (n 0))
    (wait-for-input port)
    (let ((c (read-char port)))
      (cond
       ((eof-object? c)
        (if (null? chars) c (list->string (reverse chars))))
       ((and (char=? c #\newline) (< n limit))
        (list->string (reverse (cons c chars))))
       ((char=? c #\newline)           ; the newline itself is over the limit
        (throw 'sandy-input-too-long limit))
       ((not (permitted-input-char? c))
        (discard-rest-of-line port)
        (throw 'sandy-bad-input c))
       ((< n limit)
        (loop (cons c chars) (+ n 1)))
       (else
        (discard-rest-of-line port)
        (throw 'sandy-input-too-long limit))))))

(define (incomplete-input? key args)
  "Is (KEY . ARGS) the reader's complaint that its input ended early?"
  ;; The reader has no distinct error for this, so match its messages:
  ;; "unexpected end of input while ..." and "unterminated `#| ... |#'".
  (match (cons key args)
    (('read-error _ (? string? msg) . _)
     (or (string-contains msg "unexpected end of input")
         (string-contains msg "unterminated")))
    (_ #f)))

(define (parse-datum text)
  "Try to read one datum from the start of TEXT.  Return three values:
whether a datum was found, the datum, and the text after it.  When TEXT
is only whitespace and comments, the remaining text is \"\"; when it
stops partway through a datum, it is TEXT unchanged.  Syntax errors are
thrown as usual."
  (call-with-input-string text
    (lambda (port)
      (catch #t
        (lambda ()
          (let ((datum (read port)))
            (if (eof-object? datum)
                (values #f #f "")
                (let ((rest (get-string-all port)))
                  (values #t datum (if (eof-object? rest) "" rest))))))
        (lambda (key . args)
          (if (incomplete-input? key args)
              (values #f #f text)
              (apply throw key args)))))))

;;; The loop

;; Uninterned, so guest code cannot name it; only `quit' and `exit'
;; (defined below in the guest module) can throw it.
(define quit-key (make-symbol "sandy-quit"))

(define* (run-sandbox-repl #:key
                           (input (current-input-port))
                           (output (current-output-port))
                           (time-limit 2)
                           (allocation-limit (* 64 1024 1024))
                           (max-input 65536)
                           (max-output 16384)
                           (max-side-output (* 64 1024))
                           (idle-timeout 600)
                           (prompt "sandbox> ")
                           (show-banner? #t)
                           (handle-signals? #t))
  "Run a sandboxed REPL reading from INPUT and writing to OUTPUT until
end of file, (quit), or IDLE-TIMEOUT seconds without input.  With
HANDLE-SIGNALS?, Ctrl-C abandons the current input or evaluation instead
of killing the process.  Set IDLE-TIMEOUT to #f to disable it; the idle
timer uses SIGALRM, as does the evaluation time limit."
  ;; One sandbox module per session, so definitions persist between
  ;; evaluations but not between sessions.
  (define module (make-sandy-module))
  ;; Text entered but not yet evaluated: the rest of a line after an
  ;; expression, or the start of an unfinished one.
  (define pending "")

  (define (show str)
    (display str output)
    (force-output output))

  (define (show-error key args)
    (let ((text (render args
                        (lambda (args port) (write-error port key args))
                        max-output time-limit allocation-limit)))
      (show text)
      (unless (string-suffix? "\n" text)
        (show "\n"))))

  ;; All values of one evaluation are rendered together, so they share
  ;; one output budget: returning many values cannot multiply it.
  (define (show-values vals)
    (let ((vals (remove unspecified? vals)))
      (unless (null? vals)
        (show (render vals
                      (lambda (vals port)
                        (for-each (lambda (v) (write v port) (newline port))
                                  vals))
                      max-output time-limit allocation-limit))
        (unless (zero? (port-column output))
          (show "\n")))))

  ;; Parse the next expression from PENDING, reading more lines until
  ;; one is complete.  `dynamic-wind' cancels the idle alarm however
  ;; this ends, including read errors and Ctrl-C.
  (define (read-expression)
    (dynamic-wind
      (lambda ()
        (when idle-timeout (alarm idle-timeout)))
      (lambda ()
        (let loop ()
          (call-with-values
              (lambda ()
                ;; The allocation limit also caps the stack, which
                ;; bounds deeply nested input.
                (call-with-allocation-limit
                 allocation-limit
                 (lambda () (parse-datum pending))
                 (lambda () (throw 'sandy-input-too-long max-input))))
            (lambda (found? datum rest)
              (set! pending rest)
              (if found?
                  datum
                  (let ((line (read-line-bounded
                               input (- max-input (string-length pending)))))
                    (cond
                     ((eof-object? line)
                      ;; End of input.  Reading what is left either
                      ;; returns EOF or raises the reader's own error
                      ;; for an unfinished expression.
                      (let ((text pending))
                        (set! pending "")
                        (call-with-input-string text read)))
                     (else
                      (set! pending (string-append pending line))
                      ;; Input arrived: the idle timer starts over.
                      (when idle-timeout (alarm idle-timeout))
                      (loop)))))))))
      (lambda ()
        (when idle-timeout (alarm 0))
        ;; The user's Enter left the terminal at column 0, though
        ;; OUTPUT's column count still points after the prompt.
        (set-port-column! output 0))))

  ;; The empty input string keeps guest `read-char' from consuming REPL
  ;; input.  #:sever-module? #f keeps MODULE alive for the next round.
  (define (evaluate expr)
    ;; A fresh cap per evaluation: the budget is per expression, so one
    ;; expression's output cannot starve the next.  Guest side-effect
    ;; output (display/write/format) is bounded here; the return value is
    ;; bounded separately by `render' via MAX-OUTPUT.
    (let ((capped (make-capped-output-port output max-side-output)))
      (with-input-from-string ""
        (lambda ()
          (with-output-to-port capped
            (lambda ()
              (eval-in-sandbox expr
                               #:module module
                               #:sever-module? #f
                               #:time-limit time-limit
                               #:allocation-limit allocation-limit)))))))

  ;; Decode the terminal as UTF-8 whatever the locale; invalid bytes
  ;; become U+FFFD, which the input screen then refuses.
  (when (file-port? input)
    (set-port-encoding! input "UTF-8")
    (set-port-conversion-strategy! input 'substitute))
  (when (file-port? output)
    (set-port-encoding! output "UTF-8"))

  (module-define! module 'quit (lambda _ (throw quit-key)))
  (module-define! module 'exit (lambda _ (throw quit-key)))

  ;; The handler runs as an async, so the throw lands in `read' or in
  ;; guest code; both are caught and return to the prompt.
  (when handle-signals?
    (sigaction SIGINT (lambda (sig) (throw 'sandy-interrupt))))
  ;; `eval-in-sandbox' borrows SIGALRM for its time limit and restores
  ;; this handler; the idle alarm is always cancelled before evaluation.
  (when idle-timeout
    (sigaction SIGALRM
      (lambda (sig)
        (display "\n;;; Idle too long; goodbye.\n" output)
        (force-output output)
        (primitive-exit 0))))

  (when show-banner?
    (show (format #f "GNU Guile ~a sandbox.  Each evaluation is limited to ~as and ~a MB.
No files, processes, network, or host modules.  Ctrl-D or (quit) exits.~%"
                  (version) time-limit
                  (quotient allocation-limit (* 1024 1024)))))

  (define (eval-and-print expr)
    "Evaluate EXPR and print its values.  Return #f if the guest quit."
    (catch #t
      (lambda ()
        (call-with-values (lambda () (evaluate expr))
          (lambda vals (show-values vals)))
        #t)
      (lambda (key . args)
        (cond
         ((eq? key quit-key) #f)
         ((eq? key 'sandy-interrupt) (show "\n;;; Interrupted.\n") #t)
         (else (show-error key args) #t)))))

  ;; One prompt-read-eval-print cycle per iteration; returns when the
  ;; session ends.  Reading is caught separately from evaluation because
  ;; a failed read must also discard the pending text it choked on.  The
  ;; read result is tagged (ok . datum) or (key . args) for `match'.
  (define (session)
    (let loop ()
      ;; Start the prompt on a fresh line if guest output did not end one.
      (unless (zero? (port-column output))
        (newline output))
      (show prompt)
      (match (catch #t
               (lambda () (cons 'ok (read-expression)))
               (lambda (key . args) (cons key args)))
        (('ok . (? eof-object?))
         (show "\n"))
        (('ok . expr)
         (when (eval-and-print expr)
           (loop)))
        (('sandy-input-too-long . _)
         (set! pending "")
         (show (format #f ";;; Input too long (limit ~a characters); discarded.\n"
                       max-input))
         (loop))
        (('sandy-bad-input c)
         (set! pending "")
         (show (string-append ";;; Input rejected: character "
                              (describe-rejected-char c)
                              " is not allowed; input discarded.\n"))
         (loop))
        (('sandy-interrupt . _)
         (set! pending "")
         (show "\n;;; Interrupted.\n")
         (loop))
        ((key . args)
         (set! pending "")
         (show-error key args)
         (loop)))))

  ;; Ctrl-C throws from wherever the REPL happens to be, including the
  ;; moments between the guarded regions above (printing the prompt,
  ;; say).  Catch it around the whole session and start a fresh prompt.
  (let restart ()
    (when (catch 'sandy-interrupt
            (lambda () (session) #f)
            (lambda _
              (set! pending "")
              (show "\n;;; Interrupted.\n")
              #t))
      (restart))))

;;; Testing helper

(define* (sandbox-transcript text #:rest options)
  "Run a REPL session on the input TEXT and return everything it printed.
OPTIONS are passed on to `run-sandbox-repl'."
  (call-with-output-string
    (lambda (out)
      (call-with-input-string text
        (lambda (in)
          (apply run-sandbox-repl
                 #:input in #:output out
                 #:show-banner? #f #:handle-signals? #f #:idle-timeout #f
                 #:prompt ""
                 options))))))

;;; Command-line entry point

(define option-spec
  '((time-limit (value #t))
    (allocation-limit (value #t))
    (max-input (value #t))
    (max-output (value #t))
    (max-side-output (value #t))
    (idle-timeout (value #t))
    (help (single-char #\h))))

(define (main args)
  (let* ((opts (getopt-long args option-spec))
         ;; A bad value comes from the server's configuration: stop.
         (num (lambda (name default)
                (let ((v (option-ref opts name #f)))
                  (if v
                      (or (string->number v)
                          (begin (format (current-error-port)
                                         "bad --~a: ~a~%" name v)
                                 (exit 2)))
                      default)))))
    (when (option-ref opts 'help #f)
      (display "usage: guile-sandbox [--time-limit SECS] [--allocation-limit BYTES]
       [--max-input CHARS] [--max-output CHARS] [--max-side-output CHARS]
       [--idle-timeout SECS]\n")
      (exit 0))
    (run-sandbox-repl #:time-limit (num 'time-limit 2)
                      #:allocation-limit (num 'allocation-limit (* 64 1024 1024))
                      #:max-input (num 'max-input 65536)
                      #:max-output (num 'max-output 16384)
                      #:max-side-output (num 'max-side-output (* 64 1024))
                      #:idle-timeout (let ((t (num 'idle-timeout 600)))
                                       (and (positive? t) t)))))

;;; repl.scm ends here
