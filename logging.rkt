#lang racket/base

;; Pluggable logging for the s2s package (family convention: library
;; code never prints directly).

(require racket/contract
         racket/format)

(provide current-s2s-logger
         s2s-log-debug
         s2s-log-info
         s2s-log-warning
         s2s-log-error)

(define s2s-logger
  (make-logger 's2s #f))

(define current-s2s-logger
  (make-parameter s2s-logger (lambda (v) (or (logger? v) (eq? v #f)))))

(define (s2s-log level fmt . args)
  (define lg (current-s2s-logger))
  (when lg
    (log-message lg level
                 (string->symbol (format "~a" (logger-name lg)))
                 (apply format fmt args) #f)))

(define (s2s-log-debug fmt . args) (apply s2s-log 'debug fmt args))
(define (s2s-log-info fmt . args) (apply s2s-log 'info fmt args))
(define (s2s-log-warning fmt . args) (apply s2s-log 'warning fmt args))
(define (s2s-log-error fmt . args) (apply s2s-log 'error fmt args))
