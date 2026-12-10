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
;;;  read   at most MAX-INPUT characters per expression, under an
;;;         allocation limit (which also bounds reader recursion);
;;;         `#.' read-time evaluation is off.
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
        (string-append (get-output-string out)
                       (if (eq? key 'limit-exceeded)
                           " ...[printing stopped: limit exceeded]"
                           " ...[unprintable]"))))))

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

(define (make-counting-port in max-chars)
  "Return two values: an input port reading from IN, and a procedure
(ARMED? BOOL).  While armed, the port throws `sandy-input-too-long' once
more than MAX-CHARS characters have been read since it was armed."
  ;; Armed only while reading an expression, so error handlers can
  ;; skip the rest of an overlong line without tripping the limit.
  (let ((count 0) (armed #f))
    (values
     (make-soft-port
      (vector #f #f #f
              (lambda ()
                (when armed
                  (set! count (+ count 1))
                  (when (> count max-chars)
                    (throw 'sandy-input-too-long max-chars)))
                (read-char in))
              #f
              ;; Slot 5: characters readable without blocking.
              (lambda () (if (char-ready? in) 1 0)))
      "r")
     (lambda (on?)
       (set! count 0)
       (set! armed on?)))))

(define (skip-rest-of-line port)
  "Discard available input up to and including the next newline."
  ;; Never block for more input: that would leave the user promptless.
  (let loop ()
    (when (char-ready? port)
      (let ((c (read-char port)))
        (unless (or (eof-object? c) (char=? c #\newline))
          (loop))))))

(define (skip-to-end-of-line port)
  "Consume trailing blanks and one newline, if already available."
  (let loop ()
    (when (char-ready? port)
      (let ((c (peek-char port)))
        (cond ((eof-object? c))
              ((memv c '(#\space #\tab)) (read-char port) (loop))
              ((char=? c #\newline) (read-char port)))))))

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
  (define-values (reader arm-input-limit!) (make-counting-port input max-input))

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

  (define (show-value v)
    (unless (unspecified? v)
      (show (render v write max-output time-limit allocation-limit))
      (show "\n")))

  ;; `dynamic-wind' cancels the idle alarm and disarms the input limit
  ;; however the read ends, including read errors and Ctrl-C.
  (define (read-expression)
    (dynamic-wind
      (lambda ()
        (arm-input-limit! #t)
        (when idle-timeout (alarm idle-timeout)))
      (lambda ()
        ;; The allocation limit also caps the stack, which bounds deeply
        ;; nested input.  No time limit: waiting for the user is normal.
        (let ((expr (call-with-allocation-limit
                     allocation-limit
                     (lambda () (read reader))
                     (lambda () (throw 'sandy-input-too-long max-input)))))
          (unless (eof-object? expr)
            (skip-to-end-of-line reader))
          expr))
      (lambda ()
        (when idle-timeout (alarm 0))
        (arm-input-limit! #f))))

  ;; The empty input string keeps guest `read-char' from consuming REPL
  ;; input.  #:sever-module? #f keeps MODULE alive for the next round.
  (define (evaluate expr)
    (with-input-from-string ""
      (lambda ()
        (with-output-to-port output
          (lambda ()
            (eval-in-sandbox expr
                             #:module module
                             #:sever-module? #f
                             #:time-limit time-limit
                             #:allocation-limit allocation-limit))))))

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
          (lambda vals (for-each show-value vals)))
        #t)
      (lambda (key . args)
        (cond
         ((eq? key quit-key) #f)
         ((eq? key 'sandy-interrupt) (show "\n;;; Interrupted.\n") #t)
         (else (show-error key args) #t)))))

  ;; Reading is caught separately from evaluation because read errors
  ;; leave part of a line unread, which must be discarded.  The result
  ;; is tagged (ok . datum) or (key . args) for `match'.
  (let loop ()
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
       (skip-rest-of-line reader)
       (show (format #f ";;; Input too long (limit ~a characters); discarded.\n"
                     max-input))
       (loop))
      (('sandy-interrupt . _)
       (skip-rest-of-line reader)
       (show "\n;;; Interrupted.\n")
       (loop))
      ((key . args)
       (skip-rest-of-line reader)
       (show-error key args)
       (loop)))))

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
       [--max-input CHARS] [--max-output CHARS] [--idle-timeout SECS]\n")
      (exit 0))
    (run-sandbox-repl #:time-limit (num 'time-limit 2)
                      #:allocation-limit (num 'allocation-limit (* 64 1024 1024))
                      #:max-input (num 'max-input 65536)
                      #:max-output (num 'max-output 16384)
                      #:idle-timeout (let ((t (num 'idle-timeout 600)))
                                       (and (positive? t) t)))))

;;; repl.scm ends here
