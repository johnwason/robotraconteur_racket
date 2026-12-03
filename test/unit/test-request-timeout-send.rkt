#lang racket/base
;; The request timeout covers sending the request. A service that stops
;; reading used to hold every call whose message could not be written (and
;; every call waiting for the write lock) forever (Core CORE-HS-9). This test
;; waits for the client's request timeout (about 30 s).
(require rackunit "fake-service.rkt" "../../robotraconteur/message.rkt"
         "../../robotraconteur/client.rkt")

(define robdef "service experimental.fakestall\n\nstdver 0.10\n\nobject Obj\n    function void big(double[] x)\nend\n")

;; the service stops reading after the first call and never answers it
(define (handler en send!)
  (when (eq? (entry-type en) 'FunctionCallReq)
    (sync never-evt)))

(test-case "calls whose request cannot be written time out"
  (define cust (make-custodian))
  (define obj
    (parameterize ([current-custodian cust])
      (rr-connect (format "rr+tcp://127.0.0.1:~a/?service=svc"
                          (serve-fake robdef "experimental.fakestall.Obj" handler))
                  #:timeout 10)))
  ;; 8 calls of 8 MB each: more than the loopback socket buffers hold, so some
  ;; requests cannot be written while the service is not reading
  (define x (make-vector (* 1024 1024) 1.0))
  (define results (make-vector 8 #f))
  (define start (current-inexact-milliseconds))
  (define threads
    (for/list ([i (in-range 8)])
      (thread (lambda ()
                (vector-set! results i
                             (with-handlers ([exn:fail:robotraconteur? exn:fail:robotraconteur-error-name]
                                             [exn:fail? exn-message])
                               (rr-call obj "big" x)
                               'returned))))))
  (for ([t (in-list threads)])
    (sync/timeout (max 0 (- 45 (/ (- (current-inexact-milliseconds) start) 1000.0))) t))
  (check-true (< (- (current-inexact-milliseconds) start) 45000.0))
  (for ([r (in-vector results)])
    (check-equal? r "RobotRaconteur.RequestTimeout"))
  (custodian-shutdown-all cust))
