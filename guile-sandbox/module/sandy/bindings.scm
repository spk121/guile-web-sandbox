;;; (sandy bindings) --- the environment a hostile REPL user gets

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
;;; The sandbox module is built on (ice-9 sandbox), with three changes:
;;;
;;; 1. `datum->syntax' is replaced by a checked version.  Stock
;;;    (ice-9 sandbox) exports `datum->syntax', which lets a guest forge
;;;    identifiers in the lexical context of any identifier it can get
;;;    hold of.  Macros from (guile) hand guest macros such identifiers,
;;;    e.g. the temporary in the expansion of (cond (x => guest-macro)),
;;;    and an identifier forged from it resolves in the (guile) module,
;;;    giving the guest `system', `open-file', `primitive-exit' and the
;;;    rest.  The checked version only accepts template identifiers that
;;;    belong to the sandbox module itself.
;;;
;;; 2. A restricted `set!' is provided.  (ice-9 sandbox) leaves `set!'
;;;    out entirely because Guile's `set!' can mutate imported bindings,
;;;    i.e. (set! car cdr) would redefine `car' for the whole process.
;;;    Ours allows `set!' only on lexical variables and on top-level
;;;    variables defined in the sandbox module itself.
;;;
;;; 3. The binding set is curated: no regular expressions (C code that
;;;    the time limit cannot interrupt), no `macroexpand', and a small
;;;    set of port-free output/string-port procedures so a REPL is usable.
;;;
;;; Code:

(define-module (sandy bindings)
  #:use-module (ice-9 sandbox)
  #:use-module (system syntax)
  #:use-module (srfi srfi-1)
  #:export (sandbox-bindings
            make-sandy-module))

(define (remove-names bindings names)
  "Remove each symbol in NAMES from the import sets in BINDINGS."
  ;; An import is NAME or (EXPORTED-NAME . NAME); match on the name the
  ;; guest would see.
  (map (lambda (import-set)
         (cons (car import-set)
               (remove (lambda (import)
                         (memq (if (pair? import) (cdr import) import) names))
                       (cdr import-set))))
       bindings))

;; Output to the current output port, and string ports.  The current
;; ports themselves (the parameters) are deliberately not exposed: the
;; guest can write to whatever the REPL makes current, and can make its
;; own string ports, but cannot capture, replace, or reconfigure ports.
(define io-bindings
  '(((guile)
     display write newline write-char force-output
     simple-format read eof-object?)
    ((ice-9 ports)
     read-char peek-char char-ready? the-eof-object
     call-with-output-string with-output-to-string
     call-with-input-string with-input-from-string)
    ((ice-9 format)
     format)))

;; Escape-only continuations are built on prompts, which the sandbox
;; already allows.  Full `call/cc' stays out: re-entering a continuation
;; captured in an earlier evaluation would re-enter host frames.
(define control-bindings
  '(((ice-9 control)
     call/ec let/ec)))

(define sandbox-bindings
  (append
   (remove-names
    (append alist-bindings
            array-bindings
            bit-bindings
            bitvector-bindings
            char-bindings
            char-set-bindings
            clock-bindings
            core-bindings
            error-bindings
            fluid-bindings
            hash-bindings
            iteration-bindings
            keyword-bindings
            list-bindings
            macro-bindings
            nil-bindings
            number-bindings
            pair-bindings
            predicate-bindings
            procedure-bindings
            promise-bindings
            prompt-bindings
            ;; regexp-bindings: omitted, see commentary.
            sort-bindings
            srfi-4-bindings
            string-bindings
            symbol-bindings
            unspecified-bindings
            variable-bindings
            vector-bindings
            version-bindings
            mutating-alist-bindings
            mutating-array-bindings
            mutating-bitvector-bindings
            mutating-fluid-bindings
            mutating-hash-bindings
            mutating-list-bindings
            mutating-pair-bindings
            mutating-sort-bindings
            mutating-srfi-4-bindings
            mutating-string-bindings
            mutating-variable-bindings
            mutating-vector-bindings)
    ;; datum->syntax is re-added in checked form by make-sandy-module.
    '(datum->syntax macroexpand))
   io-bindings
   control-bindings))

(define (make-checked-datum->syntax module)
  (let ((name (module-name module)))
    ;; `syntax-module' is the module an identifier's free references
    ;; resolve in.  Identifiers the guest writes report the sandbox;
    ;; ones introduced by (guile) macros report (guile) and are refused.
    (lambda (template datum . rest)
      (unless (equal? (syntax-module template) name)
        (syntax-violation 'datum->syntax
                          "template identifier does not belong to the sandbox"
                          template))
      (apply datum->syntax template datum rest))))

(define (make-restricted-set! module)
  (define mod-name (module-name module))
  ;; Runtime half of a top-level `set!'.  `module-local-variable' sees
  ;; only the guest's own definitions, never imported bindings.
  (define (set-toplevel! name value)
    (let ((var (module-local-variable module name)))
      (unless (and var (variable-bound? var))
        (scm-error 'unbound-variable "set!"
                   "Unbound variable (only variables defined in the sandbox can be set!): ~S"
                   (list name) #f))
      (variable-set! var value)))
  (make-syntax-transformer
   'set! 'macro
   (lambda (form)
     (syntax-case form ()
       ((_ id value)
        (identifier? #'id)
        ;; Ask the expander what ID refers to at this point in the code.
        (call-with-values (lambda () (syntax-local-binding #'id))
          (lambda (type info)
            (case type
              ((lexical)
               ;; A local variable: Guile's own `set!' is safe here.
               #'(set! id value))
              ((global)
               ;; INFO is (NAME . MODULE-NAME): where the identifier
               ;; resolves.  Only the sandbox's own top level qualifies;
               ;; whether the variable is local rather than imported is
               ;; checked when the assignment runs.
               (unless (equal? (cdr info) mod-name)
                 (syntax-violation 'set! "cannot set! a binding outside the sandbox"
                                   form #'id))
               ;; Insert the procedure itself as a constant, so the
               ;; expansion names nothing the guest could rebind.
               #`((quote #,set-toplevel!) (quote #,(datum->syntax #'id (car info))) value))
              ;; Macros, pattern variables and the like.
              (else
               (syntax-violation 'set! "not a variable that can be set!"
                                 form #'id))))))
       (_
        (syntax-violation 'set! "bad set! syntax" form))))))

(define (make-sandy-module)
  "Return a fresh sandbox module for one REPL session."
  (let ((m (make-sandbox-module sandbox-bindings)))
    (module-define! m 'datum->syntax (make-checked-datum->syntax m))
    (module-define! m 'set! (make-restricted-set! m))
    m))

;;; bindings.scm ends here
