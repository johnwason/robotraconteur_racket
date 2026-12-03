#lang racket/base
;; Enum values are int32: the implicit value after 2147483647 was accepted as
;; 2147483648, which then failed when packed (Core CORE-FS-16)
(require rackunit "../../robotraconteur/robdef.rkt")

(define head "service example.enumrange\n\nstdver 0.10\n\n")
(check-exn exn:fail? (lambda () (parse-robdef (string-append head "enum E\na = 2147483647,\nb\nend\n"))))
(check-exn exn:fail? (lambda () (parse-robdef (string-append head "enum E\na = 2147483648\nend\n"))))
(define d (parse-robdef (string-append head "enum E\na = 2147483646,\nb\nend\n")))
(check-equal? (cdr (cadr (enumdef-values (hash-ref (servicedef-enums d) "E")))) 2147483647)
