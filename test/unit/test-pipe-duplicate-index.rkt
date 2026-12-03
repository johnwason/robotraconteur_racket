#lang racket/base
;; A pipe connect reply with an index already in use is refused. It replaced
;; the open endpoint, which then stopped getting packets (Core CORE-RD-32).
(require rackunit "fake-service.rkt" "../../robotraconteur/message.rkt"
         "../../robotraconteur/client.rkt")

(define robdef "service experimental.fakepipedup\n\nstdver 0.10\n\nobject Obj\n    pipe double p\nend\n")

(define connects 0)
;; Every connect is answered with index 1; after the second, a packet for index 1
(define (handler en send!)
  (case (entry-type en)
    [(PipeConnectReq)
     (set! connects (add1 connects))
     (send! (list (entry 'PipeConnectRet "svc" "p" (entry-request-id en) 0 ""
                         (list (make-elem "index" dt-int32 (vector 1))))))
     (when (= connects 2)
       (send! (list (entry 'PipePacket "svc" "p" 0 0 ""
                           (list (make-elem "1" dt-dictionary
                                            (list (make-elem "packetnumber" dt-uint32 (vector 1))
                                                  (make-elem "packet" dt-double (vector 9.0)))))))))]
    [else (void)]))

(test-case "a second endpoint with the same index is refused, the first keeps receiving"
  (define obj (rr-connect (format "rr+tcp://127.0.0.1:~a/?service=svc"
                                  (serve-fake robdef "experimental.fakepipedup.Obj" handler))
                          #:timeout 10))
  (define p1 (rr-pipe-connect obj "p"))
  (check-equal? (rr-pipe-endpoint-index p1) 1)
  (check-exn exn:fail? (lambda () (rr-pipe-connect obj "p")))
  (check-equal? (rr-pipe-receive p1 #:timeout 5) 9.0)
  (rr-close obj))
