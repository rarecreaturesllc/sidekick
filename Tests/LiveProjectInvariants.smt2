; The sidebar is collected in increasing AX index order. Match includes
; visibility, role and scope. Non-sidebar indices have match = false.
; A(z,i) is the exact same bounded ancestor list in both algorithms.
(set-logic QF_AUFLIA)
(declare-const seen (Array Int Bool))
(declare-const match (Array Int Bool))
(declare-const i Int)
(declare-const p Int)
(define-fun prefix ((j Int) (before Int)) Bool
  (and (<= 0 j) (< j before) (select match j)))
(assert (>= i 0))
; Empty seen is the prefix before row zero, for an arbitrary index p.
(push)
(assert (prefix p 0))
(check-sat) ; unsat
(pop)
; Inductive step. An unmatched row leaves the set unchanged.
(push)
(assert (= (select seen p) (prefix p i)))
(define-fun next () (Array Int Bool)
  (ite (select match i) (store seen i true) seen))
(assert (distinct (select next p) (prefix p (+ i 1))))
(check-sat) ; unsat
(pop)
; A discrepancy in either direction for "contains any match" requires
; some ancestor p of i with different membership. Test an arbitrary such p.
(assert (= (select seen p) (prefix p i)))
(assert (>= p 0))
(assert (distinct (select seen p) (select match p)))
(push)
(assert (< p i))
(check-sat) ; unsat
(pop)
; Without the earlier-index property a future match can suppress a root.
(push)
(assert (= i 1))
(assert (= p 2))
(check-sat) ; sat
(pop)
; Tracking only the first root instead of all matched ancestors would
; fail when the intermediate label bridges the bounded walk.
(reset)
(set-logic QF_LIA)
(declare-const gap Int)
(assert (and (> gap 0) (<= gap 64) (> (* 2 gap) 64)))
(check-sat) ; sat
