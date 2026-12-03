#lang racket/base
;; A namedarray layout is computed once per type. It recursed into each nested
;; namedarray once per path, so a chain where each namedarray uses the earlier
;; one twice took 2^N steps; 24 types took more than 30 s. The type name comes
;; from the service (a namedarray array element), so a service could hang the
;; client (Core CORE-FS-1).
(require rackunit racket/string "../../robotraconteur/robdef.rkt" "../../robotraconteur/pack.rkt")
(require/expose "../../robotraconteur/pack.rkt" (namedarray-layout))

(define (chain n)
  (string-append
   "service example.typechain\n\nstdver 0.10\n\nnamedarray P0\nfield double a\nend\n\n"
   (string-append*
    (for/list ([i (in-range 1 n)])
      (format "namedarray P~a\nfield P~a a\nfield P~a b\nend\n\n" i (sub1 i) (sub1 i))))))

(define reg (make-type-registry))
(define d (parse-robdef (chain 40)))
(registry-add-def! reg d)
(define start (current-inexact-milliseconds))
(define-values (prim count)
  (namedarray-layout reg "example.typechain.P39" (hash-ref (servicedef-entries d) "P39")))
(check-equal? prim 'double)
(check-equal? count (expt 2 39))
(check-true (< (- (current-inexact-milliseconds) start) 5000))

;; A replaced definition gets a new layout
(registry-add-def! reg (parse-robdef "service example.typechain\n\nstdver 0.10\n\nnamedarray P0\nfield double[3] a\nend\n"))
(define-values (prim2 count2)
  (namedarray-layout reg "example.typechain.P0" (hash-ref (servicedef-entries (hash-ref (type-registry-defs reg) "example.typechain")) "P0")))
(check-equal? count2 3)
