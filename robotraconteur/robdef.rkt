#lang racket/base
;; Minimal Robot Raconteur service definition (.robdef) parser.
;; It extracts just enough type information for a dynamic client to pack and
;; unpack values: structs, pods, namedarrays, enums, objects and their members.

(require racket/string racket/list racket/match)

(provide (struct-out servicedef)
         (struct-out typedef)
         (struct-out member)
         (struct-out entrydef)
         (struct-out enumdef)
         parse-robdef
         parse-type
         primitive-type?
         numeric-primitive?)

;; name: string ; imports: list of string ; usings: hash alias -> qualified name
;; entries: hash name -> entrydef ; enums: hash name -> enumdef
;; exceptions: list of string ; source: original text
(struct servicedef (name imports usings entries enums exceptions source) #:transparent)

;; kind: 'struct 'pod 'namedarray 'object
;; members: list of member (fields for struct/pod/namedarray)
(struct entrydef (kind name members implements) #:transparent)

;; kind: 'field 'property 'function 'event 'objref 'pipe 'callback 'wire 'memory
;; type: typedef (return type for function/callback, #f for event)
;; params: list of (cons name typedef) for function/event/callback, else '()
;; modifiers: list of string
(struct member (kind name type params modifiers) #:transparent)

;; Type descriptor.
;; base:      symbol for primitive types ('double 'int32 'string 'varvalue ...)
;;            or a string for named types (possibly qualified)
;; array:     #f | 'array | 'multidim
;; dims:      list of dimension lengths (empty when variable), only for arrays
;; varlen?:   #t if the array length is variable ("[]", "[N-]" or "[*]")
;; container: #f | 'map-int | 'map-string | 'list | 'generator
(struct typedef (base array dims varlen? container) #:transparent)

;; values: list of (cons name integer)
(struct enumdef (name values) #:transparent)

(define primitive-names
  '("double" "single" "int8" "uint8" "int16" "uint16" "int32" "uint32"
    "int64" "uint64" "string" "cdouble" "csingle" "bool" "varvalue" "varobject"
    "void"))

(define (primitive-name? s) (and (memf (lambda (x) (equal? x s)) primitive-names) #t))
(define (primitive-type? s) (and (symbol? s) (primitive-name? (symbol->string s)) #t))
(define (numeric-primitive? s)
  (and (symbol? s) (memq s '(double single int8 uint8 int16 uint16 int32 uint32
                              int64 uint64 cdouble csingle bool))
       #t))

;; ---------------------------------------------------------------------------
;; Whitespace trimming

;; Same result as racket/string's string-trim with the default separator
;; (\s: ASCII space, tab, newline, formfeed and return), in linear time. The
;; definition text comes from the service, and string-trim (Racket 8.10) is
;; quadratic in the length of a whitespace run inside the string: one line
;; with a long run of spaces took minutes. This definition shadows the
;; racket/string import.
(define (trim-char? c)
  (memv c '(#\space #\tab #\newline #\page #\return)))

(define (string-trim s)
  (define n (string-length s))
  (define start (let loop ([i 0]) (if (and (< i n) (trim-char? (string-ref s i))) (loop (add1 i)) i)))
  (define end (let loop ([i n]) (if (and (> i start) (trim-char? (string-ref s (sub1 i)))) (loop (sub1 i)) i)))
  (if (and (= start 0) (= end n)) s (substring s start end)))

;; ---------------------------------------------------------------------------
;; Type parsing

(define type-rx #px"^([A-Za-z_][A-Za-z0-9_.]*)(\\[[^\\]]*\\])?(\\{[^}]*\\})?$")

;; An array dimension: decimal digits, in the int32 range. The text comes
;; from the service; string->number would also accept "-1", "1/2", "1e400"
;; or a costly exact exponent such as "#e1e1000000000".
(define (parse-dim s)
  (define n (and (regexp-match? #px"^[0-9]{1,10}$" s) (string->number s 10)))
  (unless (and n (<= n 2147483647))
    (error 'parse-type "invalid array dimension: ~e" s))
  n)

(define (parse-type str)
  (define s (string-trim str))
  (match (regexp-match type-rx s)
    [#f (error 'parse-type "invalid type: ~a" s)]
    [(list _ base arr cont)
     (define b (if (primitive-name? base) (string->symbol base) base))
     (define-values (array dims varlen?)
       (cond
         [(not arr) (values #f '() #f)]
         [else
          (define inner (string-trim (substring arr 1 (sub1 (string-length arr)))))
          (cond
            [(equal? inner "") (values 'array '() #t)]
            [(equal? inner "*") (values 'multidim '() #t)]
            [(string-contains? inner ",")
             (values 'multidim
                     (map (lambda (x) (parse-dim (string-trim x)))
                          (string-split inner ","))
                     #f)]
            [(regexp-match #px"^(\\d+)-$" inner)
             => (lambda (m) (values 'array (list (parse-dim (cadr m))) #t))]
            [else (values 'array (list (parse-dim inner)) #f)])]))
     (define container
       (and cont
            (match (string-trim (substring cont 1 (sub1 (string-length cont))))
              ["int32" 'map-int]
              ["string" 'map-string]
              ["list" 'list]
              ["generator" 'generator]
              [c (error 'parse-type "invalid container: ~a" c)])))
     (typedef b array dims varlen? container)]))

;; ---------------------------------------------------------------------------
;; Line handling

(define (strip-comment line)
  ;; '#' starts a comment unless inside a string literal (constants)
  (let loop ([i 0] [in-str #f])
    (cond
      [(>= i (string-length line)) line]
      [(char=? (string-ref line i) #\") (loop (add1 i) (not in-str))]
      [(and (not in-str) (char=? (string-ref line i) #\#)) (substring line 0 i)]
      [else (loop (add1 i) in-str)])))

;; split "a, b[2,3] c, d" on top-level commas
(define (split-top-commas s)
  (let loop ([i 0] [depth 0] [start 0] [acc '()])
    (cond
      [(>= i (string-length s))
       (reverse (cons (substring s start) acc))]
      [else
       (define c (string-ref s i))
       (cond
         [(memv c '(#\[ #\{ #\()) (loop (add1 i) (add1 depth) start acc)]
         [(memv c '(#\] #\} #\))) (loop (add1 i) (sub1 depth) start acc)]
         [(and (char=? c #\,) (= depth 0))
          (loop (add1 i) depth (add1 i) (cons (substring s start i) acc))]
         [else (loop (add1 i) depth start acc)])])))

;; "[readonly, nolock]" trailing modifiers (must be separated by whitespace,
;; otherwise it is an array type such as "double[]")
(define (split-modifiers s)
  (match (regexp-match #px"^(.*\\S)\\s+\\[([^\\]]*)\\]\\s*$" s)
    [(list _ body mods) (values body (map string-trim (string-split mods ",")))]
    [_ (values s '())]))

(define (parse-params s)
  (define t (string-trim s))
  (if (equal? t "")
      '()
      (for/list ([p (in-list (split-top-commas t))])
        (match (regexp-match #px"^\\s*(\\S+)\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*$" p)
          [(list _ ty nm) (cons nm (parse-type ty))]
          [_ (error 'parse-robdef "invalid parameter: ~a" p)]))))

(define (parse-member line)
  (define-values (body mods) (split-modifiers line))
  (match (regexp-match #px"^(\\w+)\\s+(.*)$" body)
    [(list _ kind rest)
     (case kind
       [("field" "property" "pipe" "wire" "memory" "objref")
        (match (regexp-match #px"^(\\S+)\\s+([A-Za-z_][A-Za-z0-9_]*)$" (string-trim rest))
          [(list _ ty nm) (member (string->symbol kind) nm (parse-type ty) '() mods)]
          [_ (error 'parse-robdef "invalid member: ~a" line)])]
       [("function" "callback")
        (match (regexp-match #px"^(\\S+)\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*\\((.*)\\)$" (string-trim rest))
          [(list _ ty nm ps)
           (member (string->symbol kind) nm (parse-type ty) (parse-params ps) mods)]
          [_ (error 'parse-robdef "invalid member: ~a" line)])]
       [("event")
        (match (regexp-match #px"^([A-Za-z_][A-Za-z0-9_]*)\\s*\\((.*)\\)$" (string-trim rest))
          [(list _ nm ps) (member 'event nm #f (parse-params ps) mods)]
          [_ (error 'parse-robdef "invalid member: ~a" line)])]
       [else #f])]
    [_ #f]))

;; regexp-replace* and string-split on a string take time quadratic in its
;; length in Racket CS (200,000 import lines took 79 s), so the whole text and
;; enum bodies are joined and split as UTF-8 bytes. The separators are ASCII,
;; so every part is valid UTF-8.
(define (split-text-bytes b rx)
  (for/list ([p (in-list (regexp-split rx b))]) (bytes->string/utf-8 p)))

(define (parse-enum-values text)
  (define-values (vals _)
    (for/fold ([acc '()] [next 0])
              ([part (in-list (split-text-bytes (string->bytes/utf-8 text) #rx#","))]
               #:unless (equal? (string-trim part) ""))
      (match (regexp-match #px"^\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*(?:=\\s*([-+]?(?:0x[0-9A-Fa-f]+|\\d+)))?\\s*$" part)
        [(list _ nm #f)
         ;; the implicit value after 2147483647 does not fit an int32 (as the C++ core)
         (when (> next 2147483647)
           (error 'parse-robdef "enum implicit value out of range: ~a" nm))
         (values (cons (cons nm next) acc) (add1 next))]
        [(list _ nm v)
         (define hex? (regexp-match? #px"0x" v))
         (define n (if hex?
                       (let ([neg (string-prefix? v "-")])
                         (* (if neg -1 1)
                            (string->number (cadr (regexp-match #px"0x([0-9A-Fa-f]+)" v)) 16)))
                       (string->number v)))
         (unless (or hex? (<= -2147483648 n 2147483647))
           (error 'parse-robdef "enum value out of range: ~a" nm))
         (values (cons (cons nm n) acc) (add1 n))]
        [_ (error 'parse-robdef "invalid enum value: ~a" part)])))
  (reverse vals))

;; Pod and namedarray fields are numeric values, enums (pods only), or other
;; pods and namedarrays, never strings, varvalues, objects or containers, as
;; the C++ core's service definition verifier requires.
(define (check-value-type-fields kind name members)
  (for ([m (in-list members)] #:when (eq? (member-kind m) 'field))
    (define td (member-type m))
    (unless (and (not (typedef-container td))
                 (or (numeric-primitive? (typedef-base td)) (string? (typedef-base td))))
      (error 'parse-robdef "invalid field ~a in ~a ~a" (member-name m) kind name))))

;; ---------------------------------------------------------------------------
;; Top level

(define (parse-robdef text)
  ;; a trailing backslash continues the line
  (define joined (regexp-replace* #px#"\\\\[ \t]*\r?\n" (string->bytes/utf-8 text) #" "))
  (define lines
    (for/list ([l (in-list (split-text-bytes joined #rx#"\n"))])
      (string-trim (strip-comment l))))
  (define name #f)
  (define imports '())
  (define usings (make-hash))
  (define entries (make-hash))
  (define enums (make-hash))
  (define exceptions '())
  (let loop ([ls lines])
    (unless (null? ls)
      (define l (car ls))
      (cond
        [(equal? l "") (loop (cdr ls))]
        [(regexp-match #px"^service\\s+(\\S+)$" l)
         => (lambda (m) (set! name (cadr m)) (loop (cdr ls)))]
        [(regexp-match #px"^import\\s+(\\S+)$" l)
         => (lambda (m) (set! imports (cons (cadr m) imports)) (loop (cdr ls)))]
        [(regexp-match #px"^using\\s+(\\S+)(?:\\s+as\\s+(\\S+))?$" l)
         => (lambda (m)
              (define q (cadr m))
              (define alias (or (caddr m) (last (string-split q "."))))
              (hash-set! usings alias q)
              (loop (cdr ls)))]
        [(regexp-match #px"^exception\\s+(\\S+)$" l)
         => (lambda (m) (set! exceptions (cons (cadr m) exceptions)) (loop (cdr ls)))]
        [(regexp-match #px"^enum\\s+(\\S+)$" l)
         => (lambda (m)
              ;; collect until "end"
              (define-values (body rest)
                (splitf-at (cdr ls) (lambda (x) (not (regexp-match? #px"^end(\\s+enum)?$" x)))))
              (hash-set! enums (cadr m)
                         (enumdef (cadr m) (parse-enum-values (string-join body ","))))
              (loop (if (null? rest) rest (cdr rest))))]
        [(regexp-match #px"^(struct|pod|namedarray|object)\\s+(\\S+)$" l)
         => (lambda (m)
              (define kind (string->symbol (cadr m)))
              (define-values (body rest)
                (splitf-at (cdr ls)
                           (lambda (x) (not (regexp-match? #px"^end(\\s+\\w+)?$" x)))))
              (define implements
                (for/list ([b (in-list body)]
                           #:when (regexp-match? #px"^implements\\s" b))
                  (cadr (regexp-match #px"^implements\\s+(\\S+)" b))))
              (define members
                (for*/list ([b (in-list body)]
                            #:unless (equal? b "")
                            [mm (in-value (parse-member b))]
                            #:when mm)
                  mm))
              (when (memq kind '(pod namedarray))
                (check-value-type-fields kind (caddr m) members))
              (hash-set! entries (caddr m) (entrydef kind (caddr m) members implements))
              (loop (if (null? rest) rest (cdr rest))))]
        [else (loop (cdr ls))])))
  (unless name (error 'parse-robdef "service definition missing service name"))
  (servicedef name (reverse imports) usings entries enums (reverse exceptions) text))
