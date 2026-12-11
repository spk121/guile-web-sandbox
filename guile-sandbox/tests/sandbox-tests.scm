;;; sandbox-tests.scm --- escape attempts and functionality checks
;;;
;;; Run with `make check'.  Each test runs a complete REPL session on a
;;; string of input and inspects what it printed.

(use-modules (sandy repl)
             (srfi srfi-64)
             (ice-9 regex))

(define (run text . options)
  (apply sandbox-transcript text options))

(define (contains? haystack needle)
  (and (string-contains haystack needle) #t))

(define-syntax-rule (test-output name input expected)
  (test-assert name
    (let ((out (run input)))
      (or (contains? out expected)
          (begin (format #t "~%--- ~a~%input:  ~s~%output: ~s~%" name input out)
                 #f)))))

(define-syntax-rule (test-no-output name input forbidden)
  (test-assert name
    (let ((out (run input)))
      (or (not (contains? out forbidden))
          (begin (format #t "~%--- ~a~%input:  ~s~%output: ~s~%" name input out)
                 #f)))))

(test-begin "sandy")

;;; Ordinary use

(test-group "functionality"
  (test-output "arithmetic" "(+ 1 2)\n" "3")
  (test-output "definitions persist" "(define (sq x) (* x x))\n(sq 12)\n" "144")
  (test-output "display" "(display \"hello\")\n" "hello")
  (test-output "format" "(format #t \"~a+~s\" 1 \"x\")\n" "1+\"x\"")
  (test-output "string ports" "(with-output-to-string (lambda () (write 'ok)))\n" "\"ok\"")
  (test-output "read from string" "(with-input-from-string \"(a b)\" read)\n" "(a b)")
  (test-output "multiple values" "(values 1 2)\n" "1\n2")
  (test-output "set! lexical" "(let ((x 1)) (set! x 2) x)\n" "2")
  (test-output "set! sandbox top level" "(define x 1)\n(set! x 5)\nx\n" "5")
  (test-output "closure counter"
               "(define c (let ((n 0)) (lambda () (set! n (+ n 1)) n)))\n(c)\n(c)\n"
               "2")
  (test-output "mutation of own data" "(define v (vector 1 2))\n(vector-set! v 0 9)\nv\n" "#(9 2)")
  (test-output "let/ec" "(let/ec k (k 42) 0)\n" "42")
  (test-output "hygienic macro" "(define-syntax-rule (twice e) (begin e e))\n(twice (display \"x\"))\n" "xx")
  (test-output "unhygienic macro on own identifier"
               "(define-syntax def-it (lambda (s) (syntax-case s () ((k v) #`(define #,(datum->syntax #'k 'it) v)))))\n(def-it 7)\nit\n"
               "7")
  (test-output "errors are reported" "(car 1)\n" "Wrong type")
  (test-output "session continues after error" "(car 1)\n(+ 2 2)\n" "4")
  (test-output "read error recovery" ")\n(+ 3 3)\n" "6")
  (test-output "quit" "(quit)\n(display \"after\")\n" "")
  (test-no-output "nothing runs after quit" "(quit)\n(display \"after\")\n" "after"))

;;; Escapes: reaching host capabilities

(test-group "no host capabilities"
  ;; Names that would give access to the file system, processes, the
  ;; environment, the module system, or the evaluator.
  (for-each
   (lambda (name)
     (test-output (string-append "unbound: " name)
                  (string-append name "\n")
                  "Unbound variable"))
   '("system" "system*" "open-file" "open-input-file" "open-output-file"
     "delete-file" "getpid" "getenv" "setenv" "primitive-exit" "kill" "fork"
     "socket" "load" "primitive-load" "eval" "primitive-eval" "eval-string"
     "compile" "resolve-module" "resolve-interface" "current-module"
     "set-current-module" "module-ref" "module-set!" "the-root-module"
     "interaction-environment" "dynamic-wind" "call/cc"
     "call-with-current-continuation" "make-regexp" "regexp-exec"
     "macroexpand" "current-output-port" "set-current-output-port"
     "make-soft-port" "setvbuf" "read-set!" "read-hash-extend"
     "sigaction" "alarm" "call-with-blocked-asyncs" "gc"
     "dynamic-link" "pointer->procedure" "define-module" "use-modules"))
  (test-output "@@ is unavailable" "(@@ (guile) getpid)\n" "Unbound variable")
  (test-output "@ is unavailable" "(@ (ice-9 popen) open-pipe)\n" "Unbound variable")

  ;; The flaw in stock (ice-9 sandbox): forge an identifier in the
  ;; context of the temporary that `cond' passes to a guest macro.
  (test-output "datum->syntax on a captured (guile) identifier is refused"
               "(define-syntax grab (lambda (x) (syntax-case x () ((_ t) (datum->syntax #'t 'getpid)))))\n((cond (1 => grab)))\n"
               "does not belong to the sandbox")
  (test-no-output "...and does not reach getpid"
                  "(define-syntax grab (lambda (x) (syntax-case x () ((_ t) (datum->syntax #'t 'getpid)))))\n(procedure? (cond (1 => grab)))\n"
                  "#t")
  (test-output "datum->syntax with a #:source argument is still checked"
               "(define-syntax grab (lambda (x) (syntax-case x () ((_ t) (datum->syntax #'t 'getpid #:source #f)))))\n((cond (1 => grab)))\n"
               "does not belong to the sandbox")
  (test-output "user code cannot redefine datum->syntax for others"
               "(define datum->syntax (lambda a 'mine))\n(datum->syntax 1 2)\n"
               "mine")
  (test-output "define-macro output cannot use @@"
               "(define-macro (m) '(@@ (guile) getpid))\n(m)\n"
               "Unbound variable")
  (test-output "#. read-time evaluation is off" "#.(+ 1 2)\n" "read-eval?"))

;;; Escapes: changing how Guile behaves

(test-group "no host mutation"
  (test-output "set! of an imported binding is refused" "(set! car cdr)\n" "set!")
  (test-output "car still works after attempted set!" "(set! car cdr)\n(car '(1 2))\n" "1")
  (test-assert "host car untouched"
    (begin (run "(set! car cdr)\n") (eqv? (car '(1 2)) 1)))
  (test-output "set! of an undefined variable is refused" "(set! nope 1)\n" "Unbound variable")
  (test-output "shadowing is local to the sandbox"
               "(define car (lambda (x) 'hijacked))\n(car '(1 2))\n"
               "hijacked")
  (test-assert "shadowing does not leak to the host"
    (begin (run "(define car (lambda (x) 'hijacked))\n")
           (eqv? (car '(1 2)) 1)))
  (test-output "set! via captured (guile) identifier stays lexical"
               "(define-syntax g (lambda (x) (syntax-case x () ((_ t) #'(set! t 9)))))\n(cond (1 => g))\n(+ 1 1)\n"
               "2")
  (test-output "sessions do not share state"
               (begin (run "(define secret 42)\n") "secret\n")
               "Unbound variable"))

;;; Resource exhaustion

(test-group "resource limits"
  (test-output "infinite loop" "(let lp () (lp))\n" "abandoned")
  (test-output "session continues after infinite loop" "(let lp () (lp))\n(+ 1 1)\n" "2")
  (test-output "deep recursion" "(let f ((n 0)) (+ 1 (f (+ n 1))))\n" "abandoned")
  (test-output "allocation loop"
               "(let lp ((l '())) (lp (cons (make-vector 1000 0) l)))\n"
               "abandoned")
  (test-assert "sleep is cut short"
    (let ((t0 (get-internal-real-time)))
      (run "(sleep 30)\n" #:time-limit 0.5)
      (< (- (get-internal-real-time) t0) (* 5 internal-time-units-per-second))))
  (test-assert "huge result is truncated"
    (let ((out (run "(make-string 1000000 #\\a)\n" #:max-output 1000)))
      (and (< (string-length out) 2000)
           (contains? out "truncated"))))
  (test-assert "huge error payload is truncated"
    (let ((out (run "(throw 'x (make-string 1000000 #\\a))\n" #:max-output 1000)))
      (< (string-length out) 2000)))
  (test-assert "endless output is bounded by the time limit"
    (let ((out (run "(let lp () (display \"x\") (lp))\n" #:time-limit 0.2)))
      (contains? out "abandoned")))
  (test-assert "guest side-effect output is capped per expression"
    ;; Without the cap, a 0.2s display loop streams megabytes; the cap
    ;; holds it to max-side-output plus a short notice.
    (let ((out (run "(let lp () (display \"x\") (lp))\n"
                    #:time-limit 0.2 #:max-side-output 100)))
      (and (< (string-length out) 400)
           (contains? out "output truncated"))))
  (test-assert "output cap does not touch output within budget"
    (let ((out (run "(begin (display \"hi\") (+ 1 2))\n" #:max-side-output 100)))
      (and (contains? out "hi")
           (contains? out "3")
           (not (contains? out "truncated")))))
  (test-assert "output cap resets between expressions"
    ;; The second expression gets its own full budget, not the leftover.
    ;; The distinctive return values (111, 222) also confirm that hitting
    ;; the cap only drops output: evaluation runs on and still returns.
    (let ((out (run (string-append "(begin (display (make-string 80 #\\a)) 111)\n"
                                   "(begin (display (make-string 80 #\\b)) 222)\n")
                    #:max-side-output 50)))
      (and (= 2 (length (list-matches "truncated" out)))
           (contains? out "111")
           (contains? out "222"))))
  (test-output "session continues after overlong input"
               (string-append "(quote " (make-string 100000 #\a) ")\n(+ 4 4)\n")
               "8")
  (test-assert "many return values share one output budget"
    (let ((out (run "(let ((s (make-string 1000 #\\x))) (apply values (make-list 1000 s)))\n"
                    #:max-output 5000)))
      (and (< (string-length out) 6000)
           (contains? out "truncated"))))
  (test-assert "blank lines count against the input limit"
    (contains? (run (string-append "(" (make-string 15 #\a) "\n"
                                   (make-string 50 #\newline))
                    #:max-input 20)
               "Input too long"))
  (test-output "overlong input is discarded"
               (string-append "(quote " (make-string 100000 #\a) ")\n")
               "Input too long")
  (test-output "deeply nested input does not crash the reader"
               (string-append "'" (make-string 30000 #\() (make-string 30000 #\)) "\n(+ 2 3)\n")
               "5")
  (test-output "unterminated deep input is handled"
               (string-append (make-string 50000 #\() "\n")
               "end of input")
  (test-output "guest cannot read REPL input" "(read-char)\n(display \"next\")\n" "#<eof>"))

;;; Input screening: only what a terminal legitimately sends.

(test-group "input screening"
  (define (line-with c)
    (string-append "(display \"x" (string c) "y\")\n(+ 20 1)\n"))
  (for-each
   (lambda (c)
     (let ((name (string-append "rejected: U+"
                                (number->string (char->integer c) 16))))
       (test-output name (line-with c) "Input rejected")
       (test-no-output (string-append name " (not evaluated)") (line-with c) "xy")
       (test-output (string-append name " (session continues)") (line-with c) "21")))
   (list #\x0 #\x7 #\backspace #\xB #\xC #\return #\x1B #\delete
         #\x80 #\x85 #\x9F #\x2028 #\x2029 #\xFFFD
         #\x378 #\xFFFF #\x10FFFF))
  (test-output "CRLF line ending is rejected" "(+ 1 2)\r\n(+ 20 1)\n" "Input rejected")
  (test-output "rejection discards an unfinished expression"
               (string-append "(+ 1\n" (string #\x1B) "[A 2)\n(+ 20 1)\n")
               "21")
  (test-output "tab is allowed" "(+\t1\t2)\n" "3")
  (test-output "non-ASCII text is allowed"
               (string-append "(string-length \"" (string #\x1F600 #\x20AC #\xE9) "\")\n")
               "3")
  (test-output "private-use characters are designated, so allowed"
               (string-append "(string-length \"" (string #\xE000) "\")\n")
               "1"))

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "sandy")
(exit (if (zero? failures) 0 1))
