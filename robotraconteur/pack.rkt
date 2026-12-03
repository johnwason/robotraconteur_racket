#lang racket/base
;; Conversion between Racket values and Robot Raconteur message elements,
;; driven by service definition type information.
;;
;; Racket value conventions
;;   null                 'null
;;   numeric scalar       number (bool -> #t/#f, cdouble/csingle -> complex)
;;   numeric array        vector (lists are accepted when packing)
;;   multidim array       rr-multidim (dims = list, array = vector, column major)
;;   string               string
;;   struct/pod/namedarray rr-struct (type = qualified name, fields = mutable hash)
;;   pod/namedarray array vector of rr-struct
;;   enum                 integer (symbols/strings naming a value accepted when packing)
;;   map{int32}/{string}  hash
;;   list                 list
;;   varvalue             any of the above; use rr-varvalue to force a type

(require racket/list racket/string racket/match
         "message.rkt" "robdef.rkt")

(provide (struct-out rr-struct)
         (struct-out rr-multidim)
         (struct-out rr-varvalue)
         (struct-out type-registry)
         make-type-registry
         registry-add-def!
         resolve-type
         pack-elem
         unpack-elem
         new-structure
         rr-struct-ref
         rr-struct-set!
         element-name->int32)

(struct rr-struct (type fields)
  #:methods gen:custom-write
  [(define (write-proc s port mode)
     (fprintf port "#<rr-struct ~a" (rr-struct-type s))
     (for ([(k v) (in-hash (rr-struct-fields s))])
       (fprintf port " ~a=" k)
       (if mode (write v port) (display v port)))
     (write-string ">" port))])

(define (rr-struct-ref s f) (hash-ref (rr-struct-fields s) f))
(define (rr-struct-set! s f v) (hash-set! (rr-struct-fields s) f v))

(struct rr-multidim (dims array) #:transparent)

;; Explicitly typed varvalue, e.g. (rr-varvalue (vector 1 2) "int16[]")
(struct rr-varvalue (value type) #:transparent)

;; defs: hash service-name -> servicedef
(struct type-registry (defs))

(define (make-type-registry) (type-registry (make-hash)))
;; A definition that makes a pod or namedarray contain itself (directly or
;; through other pods and namedarrays, in any service definition) is
;; rejected, as the C++ core does, and the registry is left unchanged: the
;; definitions come from the service, and the layout, packing and
;; new-structure code would recurse forever.
(define (registry-add-def! reg d)
  (define defs (type-registry-defs reg))
  (define name (servicedef-name d))
  (define old (hash-ref defs name #f))
  (hash-set! defs name d)
  ;; layouts computed from the replaced definition are stale
  (hash-remove! layout-caches reg)
  (with-handlers ([(lambda (e) #t)
                   (lambda (e)
                     (if old (hash-set! defs name old) (hash-remove! defs name))
                     (raise e))])
    (check-value-type-cycles reg d)))

;; namedarray layouts already computed, per registry: qualified name -> (cons primitive count).
;; Computing a layout recursed into each nested namedarray once per path, 2^N steps for a chain
;; where each namedarray uses the earlier one twice, and the name comes from the service (an
;; unpacked namedarray array element), so a service could hang the client (as Core CORE-FS-1)
(define layout-caches (make-weak-hasheq))
(define (layout-cache reg) (hash-ref! layout-caches reg make-hash))

(define (check-value-type-cycles reg d)
  (define state (make-hash)) ; qualified name -> 'active | 'done
  (define (contained ns def)
    ;; the pods and namedarrays a pod or namedarray has as fields (types
    ;; that do not resolve yet are skipped; they are checked when added)
    (for*/list ([m (in-list (entrydef-members def))]
                #:when (eq? (member-kind m) 'field)
                [b (in-value (typedef-base (member-type m)))]
                #:when (string? b)
                [r (in-value (with-handlers ([exn:fail? (lambda (e) #f)])
                               (call-with-values (lambda () (resolve-type reg ns b)) list)))]
                #:when (and r (memq (cadr r) '(pod namedarray))))
      r))
  (define (visit q def)
    (case (hash-ref state q #f)
      [(active) (error 'robotraconteur "pod or namedarray ~a contains itself" q)]
      [(done) (void)]
      [else
       (hash-set! state q 'active)
       (for ([r (in-list (contained (qualified-ns q) def))])
         (visit (car r) (caddr r)))
       (hash-set! state q 'done)]))
  (for ([(n e) (in-hash (servicedef-entries d))]
        #:when (memq (entrydef-kind e) '(pod namedarray)))
    (visit (string-append (servicedef-name d) "." n) e)))

;; ---------------------------------------------------------------------------
;; Name resolution

(define (split-qualified q)
  (define parts (string-split q "."))
  (values (string-join (drop-right parts 1) ".") (last parts)))

;; Resolve a (possibly unqualified) type name relative to service `ns`.
;; Returns (values qualified-name kind def) where kind is one of
;; 'struct 'pod 'namedarray 'object 'enum and def is the entrydef/enumdef.
(define (resolve-type reg ns name)
  (define defs (type-registry-defs reg))
  (define (lookup svc tname)
    (define d (hash-ref defs svc #f))
    (and d
         (cond
           [(hash-ref (servicedef-entries d) tname #f)
            => (lambda (e) (list (string-append svc "." tname) (entrydef-kind e) e))]
           [(hash-ref (servicedef-enums d) tname #f)
            => (lambda (e) (list (string-append svc "." tname) 'enum e))]
           [else #f])))
  (define result
    (cond
      [(string-contains? name ".")
       (define-values (svc tname) (split-qualified name))
       (lookup svc tname)]
      [else
       (define d (hash-ref defs ns #f))
       (or (lookup ns name)
           (and d (hash-ref (servicedef-usings d) name #f)
                (let-values ([(svc tname) (split-qualified (hash-ref (servicedef-usings d) name))])
                  (lookup svc tname))))]))
  (unless result
    (error 'robotraconteur "could not resolve type ~a in service ~a" name ns))
  (apply values result))

(define (qualified-ns q) (let-values ([(svc _) (split-qualified q)]) svc))

;; ---------------------------------------------------------------------------
;; Primitive helpers

(define (prim->dt s)
  (case s
    [(double) dt-double] [(single) dt-single] [(int8) dt-int8] [(uint8) dt-uint8]
    [(int16) dt-int16] [(uint16) dt-uint16] [(int32) dt-int32] [(uint32) dt-uint32]
    [(int64) dt-int64] [(uint64) dt-uint64] [(cdouble) dt-cdouble]
    [(csingle) dt-csingle] [(bool) dt-bool] [(string) dt-string]
    [else (error 'prim->dt "not a primitive: ~a" s)]))

(define (dt->prim t)
  (case t
    [(1) 'double] [(2) 'single] [(3) 'int8] [(4) 'uint8] [(5) 'int16] [(6) 'uint16]
    [(7) 'int32] [(8) 'uint32] [(9) 'int64] [(10) 'uint64] [(12) 'cdouble]
    [(13) 'csingle] [(14) 'bool] [(11) 'string]))

(define (->vector v)
  (cond [(vector? v) v]
        [(list? v) (list->vector v)]
        [else (error 'robotraconteur "expected a vector, got ~e" v)]))

(define (scalar-type td)
  (struct-copy typedef td [array #f] [dims '()] [varlen? #f] [container #f]))
(define (no-container td) (struct-copy typedef td [container #f]))

(define (null-value? v) (eq? v 'null))

(define (check-array-length td n)
  (when (and (eq? (typedef-array td) 'array) (pair? (typedef-dims td)))
    (define len (car (typedef-dims td)))
    (if (typedef-varlen? td)
        (when (> n len) (error 'robotraconteur "array too long (max ~a): ~a" len n))
        (unless (= n len) (error 'robotraconteur "array must have length ~a, got ~a" len n)))))

(define (vector-product l) (for/fold ([p 1]) ([x l]) (* p x)))

;; ---------------------------------------------------------------------------
;; Packing

;; Pack value v of type td into an element named `name`.
;; ns is the service definition namespace that td was declared in.
(define (pack-elem reg ns name td v)
  (define-values (t tn data) (pack-data reg ns td v))
  (elem name t tn "" data))

(define (number-name i) (number->string i))

;; Element names that hold an integer (map{int32} keys, pipe endpoint
;; indexes) come from the service: accept only an optional sign and decimal
;; digits in the int32 range, as the C++ core does, else #f. string->number
;; accepts any Racket number syntax, such as "1/2", "+inf.0", or the exact
;; exponent "#e1e1000000000", which takes minutes and a lot of memory.
(define (element-name->int32 s)
  (and (regexp-match? #px"^[-+]?[0-9]{1,10}$" s)
       (let ([n (string->number s 10)])
         (and (<= -2147483648 n 2147483647) n))))

(define (pack-data reg ns td v)
  (define base (typedef-base td))
  (cond
    [(null-value? v) (values dt-void "" #f)]
    ;; containers
    [(eq? (typedef-container td) 'map-int)
     (unless (hash? v) (error 'robotraconteur "expected a hash for map{int32}: ~e" v))
     (values dt-vector ""
             (for/list ([k (in-list (sort (hash-keys v) <))])
               (pack-elem reg ns (number-name k) (no-container td) (hash-ref v k))))]
    [(eq? (typedef-container td) 'map-string)
     (unless (hash? v) (error 'robotraconteur "expected a hash for map{string}: ~e" v))
     (values dt-dictionary ""
             (for/list ([k (in-list (sort (hash-keys v) string<?))])
               (pack-elem reg ns k (no-container td) (hash-ref v k))))]
    [(eq? (typedef-container td) 'list)
     (define l (if (vector? v) (vector->list v) v))
     (values dt-list ""
             (for/list ([x (in-list l)] [i (in-naturals)])
               (pack-elem reg ns (number-name i) (no-container td) x)))]
    [(eq? base 'varvalue) (pack-var reg ns v)]
    [(eq? base 'string)
     (unless (string? v) (error 'robotraconteur "expected a string: ~e" v))
     (values dt-string "" v)]
    [(numeric-primitive? base)
     (define dt (prim->dt base))
     (case (typedef-array td)
       [(#f) (when (or (vector? v) (list? v))
               (error 'robotraconteur "expected a scalar ~a, got ~e" base v))
             (values dt "" (vector v))]
       [(array) (define vv (->vector v))
                (check-array-length td (vector-length vv))
                (values dt "" vv)]
       [(multidim) (pack-multidim dt v)])]
    [(string? base)
     (define-values (qname kind def) (resolve-type reg ns base))
     (define def-ns (qualified-ns qname))
     (case kind
       [(enum)
        (define n (enum-value def v))
        (values dt-int32 "" (vector n))]
       [(struct)
        (unless (rr-struct? v) (error 'robotraconteur "expected rr-struct for ~a: ~e" qname v))
        (values dt-structure qname (pack-fields reg def-ns def v))]
       [(pod) (pack-pod reg td qname def v)]
       [(namedarray) (pack-namedarray reg td qname def v)]
       [else (error 'robotraconteur "cannot pack value of type ~a" qname)])]
    [else (error 'robotraconteur "cannot pack type ~a" base)]))

(define (pack-multidim dt v)
  (unless (rr-multidim? v) (error 'robotraconteur "expected rr-multidim: ~e" v))
  (define dims (rr-multidim-dims v))
  (define arr (->vector (rr-multidim-array v)))
  (unless (= (vector-product dims) (vector-length arr))
    (error 'robotraconteur "multidim array dims do not match data length"))
  (values dt-multidimarray ""
          (list (elem "dims" dt-uint32 "" "" (list->vector dims))
                (elem "array" dt "" "" arr))))

(define (enum-value def v)
  (cond
    [(exact-integer? v) v]
    [(or (symbol? v) (string? v))
     (define s (if (symbol? v) (symbol->string v) v))
     (cond [(assoc s (enumdef-values def)) => cdr]
           [else (error 'robotraconteur "unknown enum value ~a for ~a" s (enumdef-name def))])]
    [else (error 'robotraconteur "invalid enum value ~e" v)]))

(define (pack-fields reg ns def s)
  (for/list ([m (in-list (entrydef-members def))]
             #:when (eq? (member-kind m) 'field))
    (define f (member-name m))
    (pack-elem reg ns f (member-type m)
               (hash-ref (rr-struct-fields s) f
                         (lambda () (error 'robotraconteur "struct missing field ~a" f))))))

;; --- pods

;; Pod and namedarray fields are flat on the wire. A field value is a scalar,
;; a vector ("T[N]", "T[N-]") or an rr-multidim ("T[M,N]", column major).
(define (field-items td v)
  (cond [(rr-multidim? v) (->vector (rr-multidim-array v))]
        [(or (rr-struct? v) (number? v) (boolean? v)) (vector v)]
        [else (->vector v)]))

(define (field-value td items)
  (case (typedef-array td)
    [(#f) (vector-ref items 0)]
    [(array) items]
    [(multidim) (rr-multidim (typedef-dims td) items)]))

(define (field-count td)
  (if (typedef-array td) (vector-product (typedef-dims td)) 1))

(define (pack-pod-array reg qname def items)
  (define ns (qualified-ns qname))
  (values dt-pod-array qname
          (for/list ([s (in-vector items)] [i (in-naturals)])
            (elem (number-name i) dt-pod "" ""
                  (for/list ([m (in-list (entrydef-members def))]
                             #:when (eq? (member-kind m) 'field))
                    (pack-pod-field reg ns m (hash-ref (rr-struct-fields s) (member-name m))))))))

;; pod fields: numeric -> always array; nested pod -> pod_array; namedarray -> namedarray_array
(define (pack-pod-field reg ns m v)
  (define td (member-type m))
  (define base (typedef-base td))
  (cond
    [(numeric-primitive? base)
     (elem (member-name m) (prim->dt base) "" "" (field-items td v))]
    [else
     (define-values (qname kind def) (resolve-type reg ns base))
     (case kind
       [(pod) (let-values ([(t tn d) (pack-pod-array reg qname def (field-items td v))])
                (elem (member-name m) t tn "" d))]
       [(namedarray) (let-values ([(t tn d) (pack-namedarray-array reg qname def (field-items td v))])
                       (elem (member-name m) t tn "" d))]
       [(enum) (elem (member-name m) dt-int32 "" "" (vector (enum-value def v)))]
       [else (error 'robotraconteur "invalid pod field type ~a" qname)])]))

(define (pack-pod reg td qname def v)
  (case (typedef-array td)
    [(#f) (pack-pod-array reg qname def (vector v))]
    [(array) (define items (->vector v))
             (check-array-length td (vector-length items))
             (pack-pod-array reg qname def items)]
    [(multidim)
     (define-values (t tn d) (pack-pod-array reg qname def (->vector (rr-multidim-array v))))
     (values dt-pod-multidimarray qname
             (list (elem "dims" dt-uint32 "" "" (list->vector (rr-multidim-dims v)))
                   (elem "array" t tn "" d)))]))

;; --- namedarrays

;; returns (values element-primitive-symbol element-count)
(define (namedarray-layout reg qname def)
  (define cache (layout-cache reg))
  (define known (hash-ref cache qname #f))
  (cond
    [known (values (car known) (cdr known))]
    [else
     (define-values (prim count) (namedarray-layout1 reg qname def))
     (hash-set! cache qname (cons prim count))
     (values prim count)]))

(define (namedarray-layout1 reg qname def)
  (define ns (qualified-ns qname))
  (for/fold ([prim #f] [count 0]) ([m (in-list (entrydef-members def))]
                                   #:when (eq? (member-kind m) 'field))
    (define td (member-type m))
    (define n (field-count td))
    (cond
      [(numeric-primitive? (typedef-base td)) (values (typedef-base td) (+ count n))]
      [(string? (typedef-base td))
       (define-values (q2 k2 d2) (resolve-type reg ns (typedef-base td)))
       (unless (eq? k2 'namedarray)
         (error 'robotraconteur "namedarray ~a field ~a is not numeric or a namedarray" qname (member-name m)))
       (define-values (p2 c2) (namedarray-layout reg q2 d2))
       (values p2 (+ count (* n c2)))]
      [else (error 'robotraconteur "invalid namedarray ~a field ~a" qname (member-name m))])))

(define (namedarray->flat reg qname def s out)
  (define ns (qualified-ns qname))
  (for ([m (in-list (entrydef-members def))] #:when (eq? (member-kind m) 'field))
    (define td (member-type m))
    (define v (hash-ref (rr-struct-fields s) (member-name m)))
    (cond
      [(numeric-primitive? (typedef-base td))
       (for ([x (in-vector (field-items td v))]) (set-box! out (cons x (unbox out))))]
      [else
       (define-values (q2 k2 d2) (resolve-type reg ns (typedef-base td)))
       (for ([x (in-vector (field-items td v))]) (namedarray->flat reg q2 d2 x out))])))

(define (pack-namedarray-array reg qname def items)
  (define-values (prim count) (namedarray-layout reg qname def))
  (define out (box '()))
  (for ([s (in-vector items)]) (namedarray->flat reg qname def s out))
  (values dt-namedarray-array qname
          (list (elem "array" (prim->dt prim) "" "" (list->vector (reverse (unbox out)))))))

(define (pack-namedarray reg td qname def v)
  (case (typedef-array td)
    [(#f) (pack-namedarray-array reg qname def (vector v))]
    [(array) (define items (->vector v))
             (check-array-length td (vector-length items))
             (pack-namedarray-array reg qname def items)]
    [(multidim)
     (define-values (t tn d) (pack-namedarray-array reg qname def (->vector (rr-multidim-array v))))
     (values dt-namedarray-multidimarray qname
             (list (elem "dims" dt-uint32 "" "" (list->vector (rr-multidim-dims v)))
                   (elem "array" t tn "" d)))]))

;; --- varvalue

(define (infer-type v)
  (cond
    [(flonum? v) "double"]
    [(boolean? v) "bool"]
    [(exact-integer? v) (if (<= (- (expt 2 31)) v (sub1 (expt 2 31))) "int32" "int64")]
    [(and (number? v) (not (real? v))) "cdouble"]
    [(real? v) "double"]
    [(string? v) "string"]
    [(vector? v)
     (cond
       [(zero? (vector-length v)) "double[]"]
       [(for/and ([x (in-vector v)]) (flonum? x)) "double[]"]
       [(for/and ([x (in-vector v)]) (boolean? x)) "bool[]"]
       [(for/and ([x (in-vector v)]) (exact-integer? x)) "int32[]"]
       [(for/and ([x (in-vector v)]) (real? x)) "double[]"]
       [(for/and ([x (in-vector v)]) (number? x)) "cdouble[]"]
       [(for/and ([x (in-vector v)]) (rr-struct? x))
        (string-append (rr-struct-type (vector-ref v 0)) "[]")]
       [else (error 'robotraconteur "cannot infer varvalue type of ~e" v)])]
    [(rr-multidim? v)
     (string-append (string-trim (infer-type (->vector (rr-multidim-array v))) "[]") "[*]")]
    [(rr-struct? v) (rr-struct-type v)]
    [(hash? v)
     (cond [(for/and ([k (in-hash-keys v)]) (exact-integer? k)) "varvalue{int32}"]
           [(for/and ([k (in-hash-keys v)]) (string? k)) "varvalue{string}"]
           [else (error 'robotraconteur "map keys must be all int32 or all string")])]
    [(list? v) "varvalue{list}"]
    [else (error 'robotraconteur "cannot infer varvalue type of ~e" v)]))

(define (pack-var reg ns v)
  (cond
    [(null-value? v) (values dt-void "" #f)]
    [(rr-varvalue? v)
     (pack-data reg ns (parse-type (rr-varvalue-type v)) (rr-varvalue-value v))]
    [else (pack-data reg ns (parse-type (infer-type v)) v)]))

;; ---------------------------------------------------------------------------
;; Unpacking

;; td may be #f (unknown/varvalue): then unpacking is self-describing.
(define (unpack-elem reg ns td e)
  (define t (elem-type e))
  (define d (elem-data e))
  (define scalar? (and td (not (typedef-container td)) (not (typedef-array td))
                       (not (eq? (typedef-base td) 'varvalue))))
  (define child-td (and td (not (eq? (typedef-base td) 'varvalue)) (no-container td)))
  (cond
    [(= t dt-void) 'null]
    [(= t dt-string) d]
    [(numeric-dt? t)
     (cond
       [scalar?
        (check-scalar-type reg ns td t)
        (unless (= (vector-length d) 1)
          (error 'robotraconteur "expected a scalar, got ~a elements" (vector-length d)))
        (vector-ref d 0)]
       [else d])]
    [(= t dt-vector)
     (for/hash ([x (in-list d)])
       (values (or (element-name->int32 (elem-name x))
                   (error 'robotraconteur "invalid map{int32} key ~e" (elem-name x)))
               (unpack-elem reg ns child-td x)))]
    [(= t dt-dictionary)
     (for/hash ([x (in-list d)])
       (values (elem-name x) (unpack-elem reg ns child-td x)))]
    [(= t dt-list)
     (for/list ([x (in-list d)]) (unpack-elem reg ns child-td x))]
    [(= t dt-multidimarray)
     (define a (find-elem d "array"))
     (unless (and (numeric-dt? (elem-type a))
                  (not (and td (numeric-primitive? (typedef-base td))
                            (not (= (elem-type a) (prim->dt (typedef-base td)))))))
       (error 'robotraconteur "invalid multidim array element type ~a" (elem-type a)))
     (rr-multidim (multidim-dims d (vector-length (elem-data a))) (elem-data a))]
    [(= t dt-structure) (unpack-struct reg (elem-type-name e) d)]
    [(= t dt-pod-array)
     (define items (unpack-pod-array reg (elem-type-name e) d))
     (if (and scalar? (= (vector-length items) 1)) (vector-ref items 0) items)]
    [(= t dt-pod-multidimarray)
     (define a (find-elem d "array"))
     (unless (= (elem-type a) dt-pod-array)
       (error 'robotraconteur "invalid pod multidim array element type ~a" (elem-type a)))
     (define items (unpack-pod-array reg (elem-type-name a) (elem-data a)))
     (rr-multidim (multidim-dims d (vector-length items)) items)]
    [(= t dt-namedarray-array)
     (define items (unpack-namedarray-array reg (elem-type-name e) d))
     (if (and scalar? (= (vector-length items) 1)) (vector-ref items 0) items)]
    [(= t dt-namedarray-multidimarray)
     (define a (find-elem d "array"))
     (unless (= (elem-type a) dt-namedarray-array)
       (error 'robotraconteur "invalid namedarray multidim array element type ~a" (elem-type a)))
     (define items (unpack-namedarray-array reg (elem-type-name a) (elem-data a)))
     (rr-multidim (multidim-dims d (vector-length items)) items)]
    [else (error 'robotraconteur "cannot unpack data type ~a" t)]))

;; A numeric element for a scalar member must have the member's type (an
;; enum is sent as int32), as the C++ core's CastData requires.
(define (check-scalar-type reg ns td t)
  (define base (typedef-base td))
  (define want
    (cond
      [(numeric-primitive? base) (prim->dt base)]
      [(string? base)
       (define-values (q kind def) (resolve-type reg ns base))
       (and (eq? kind 'enum) dt-int32)]
      [else #f]))
  (unless (eqv? want t)
    (error 'robotraconteur "data type ~a does not match ~a" t base)))

;; The dims of a multidim array element: a uint32 array whose product is the
;; number of array elements n
(define (multidim-dims d n)
  (define e (find-elem d "dims"))
  (unless (= (elem-type e) dt-uint32)
    (error 'robotraconteur "invalid multidim array dims type ~a" (elem-type e)))
  (define dims (vector->list (elem-data e)))
  (unless (= (vector-product dims) n)
    (error 'robotraconteur "multidim array dims ~a do not match ~a elements" dims n))
  dims)

(define (field-members def)
  (filter (lambda (m) (eq? (member-kind m) 'field)) (entrydef-members def)))

(define (unpack-struct reg qname elems)
  (define-values (q kind def) (resolve-type reg "" qname))
  (unless (eq? kind 'struct) (error 'robotraconteur "~a is not a struct" q))
  (check-nested "struct" elems)
  (define ns (qualified-ns q))
  (define h (make-hash))
  (for ([m (in-list (field-members def))])
    (define e (find-elem* elems (member-name m)))
    (hash-set! h (member-name m) (if e (unpack-elem reg ns (member-type m) e) 'null)))
  (rr-struct q h))

;; Nested data from the service: elems must be a list of elements
(define (check-nested who elems)
  (unless (and (list? elems) (andmap elem? elems))
    (error 'robotraconteur "invalid ~a data" who)))

;; The number of items for a pod field must fit its type
(define (check-field-items td name items)
  (define n (vector-length items))
  (case (typedef-array td)
    [(#f) (unless (= n 1) (error 'robotraconteur "pod field ~a must have one element, got ~a" name n))]
    [(array) (check-array-length td n)]
    [(multidim) (unless (= n (vector-product (typedef-dims td)))
                  (error 'robotraconteur "pod field ~a has ~a elements, expected ~a"
                         name n (vector-product (typedef-dims td))))]))

(define (unpack-pod-array reg qname elems)
  (define-values (q kind def) (resolve-type reg "" qname))
  (unless (eq? kind 'pod) (error 'robotraconteur "~a is not a pod" q))
  (check-nested "pod array" elems)
  (define ns (qualified-ns q))
  (for/vector ([pe (in-list elems)])
    (define fields (elem-data pe))
    (check-nested "pod" fields)
    (define h (make-hash))
    (for ([m (in-list (field-members def))])
      (define td (member-type m))
      (define fe (find-elem fields (member-name m)))
      (define items
        (cond
          [(numeric-dt? (elem-type fe)) (elem-data fe)]
          [(= (elem-type fe) dt-pod-array)
           (unpack-pod-array reg (elem-type-name fe) (elem-data fe))]
          [(= (elem-type fe) dt-namedarray-array)
           (unpack-namedarray-array reg (elem-type-name fe) (elem-data fe))]
          [else (error 'robotraconteur "invalid pod field ~a" (member-name m))]))
      (check-field-items td (member-name m) items)
      (hash-set! h (member-name m) (field-value td items)))
    (rr-struct q h)))

;; flat: vector, pos: box index -> rr-struct
(define (flat->namedarray reg qname def flat pos)
  (define ns (qualified-ns qname))
  (define (next!) (begin0 (vector-ref flat (unbox pos)) (set-box! pos (add1 (unbox pos)))))
  (define h (make-hash))
  (for ([m (in-list (field-members def))])
    (define td (member-type m))
    (define (one)
      (if (numeric-primitive? (typedef-base td))
          (next!)
          (let-values ([(q2 k2 d2) (resolve-type reg ns (typedef-base td))])
            (flat->namedarray reg q2 d2 flat pos))))
    (hash-set! h (member-name m)
               (field-value td (for/vector ([i (in-range (field-count td))]) (one)))))
  (rr-struct qname h))

(define (unpack-namedarray-array reg qname elems)
  (define-values (q kind def) (resolve-type reg "" qname))
  (unless (eq? kind 'namedarray) (error 'robotraconteur "~a is not a namedarray" q))
  (check-nested "namedarray array" elems)
  (define-values (prim count) (namedarray-layout reg q def))
  (unless (and prim (> count 0)) (error 'robotraconteur "namedarray ~a has no elements" q))
  (define a (find-elem elems "array"))
  (unless (= (elem-type a) (prim->dt prim))
    (error 'robotraconteur "invalid namedarray ~a array element type ~a" q (elem-type a)))
  (define flat (elem-data a))
  (unless (zero? (remainder (vector-length flat) count))
    (error 'robotraconteur "namedarray ~a array length ~a is not a multiple of ~a" q (vector-length flat) count))
  (define pos (box 0))
  (for/vector ([i (in-range (quotient (vector-length flat) count))])
    (flat->namedarray reg q def flat pos)))

;; ---------------------------------------------------------------------------
;; Construct a new structure with default field values

(define (default-value reg ns td)
  (define base (typedef-base td))
  (define (zero-of b)
    (case b
      [(double single) 0.0] [(cdouble csingle) 0.0+0.0i] [(bool) #f] [else 0]))
  (cond
    [(typedef-container td) 'null]
    [(eq? base 'string) ""]
    [(eq? base 'varvalue) 'null]
    [(numeric-primitive? base)
     (case (typedef-array td)
       [(#f) (zero-of base)]
       [(array) (if (typedef-varlen? td)
                    (vector)
                    (make-vector (car (typedef-dims td)) (zero-of base)))]
       [(multidim) (if (typedef-varlen? td)
                       (rr-multidim '(0) (vector))
                       (rr-multidim (typedef-dims td)
                                    (make-vector (vector-product (typedef-dims td))
                                                 (zero-of base))))])]
    [else
     (define-values (q kind def) (resolve-type reg ns base))
     (case kind
       [(enum) (cdr (car (enumdef-values def)))]
       [(struct) 'null]
       [(pod namedarray)
        (case (typedef-array td)
          [(#f) (new-structure reg q)]
          [(array) (if (typedef-varlen? td)
                       (vector)
                       (for/vector ([i (in-range (car (typedef-dims td)))])
                         (new-structure reg q)))]
          [(multidim) (if (typedef-varlen? td)
                          (rr-multidim '(0) (vector))
                          (rr-multidim (typedef-dims td)
                                       (for/vector ([i (in-range (vector-product (typedef-dims td)))])
                                         (new-structure reg q))))])]
       [else 'null])]))

(define (new-structure reg qname)
  (define-values (q kind def) (resolve-type reg "" qname))
  (unless (memq kind '(struct pod namedarray))
    (error 'robotraconteur "~a is not a struct, pod or namedarray" qname))
  (define ns (qualified-ns q))
  (rr-struct q (make-hash
                (for/list ([m (in-list (field-members def))])
                  (cons (member-name m) (default-value reg ns (member-type m)))))))
