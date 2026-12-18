; z3 -smt2 Tests/LiveWindowInvariants.smt2
; Reduce two duplicate-free window lists to cardinalities of disjoint
; regions. Assume faithful identifiers, a stable app and a standard focused
; destination. This models windowChange after its distinctness checks.
(set-logic QF_LIA)
(declare-const both Int)
(declare-const removed Int)
(declare-const added Int)
(declare-const fresh Bool)
(declare-const creating Bool)
(define-fun prior () Int (+ both removed))
(define-fun current () Int (+ both added))
(assert (and (>= both 0) (>= removed 0) (>= added 0) (<= 1 prior 128) (> current 0)))
; Destination is in the new list. Its identity differs from the original.
(assert (ite fresh (>= added 1) (and (>= both 1) (>= prior 2))))
(define-fun accepted () Bool
  (and (= current (+ prior (ite creating 1 0)))
       (ite creating (and fresh (= removed 0)) (and (= removed 0) (= added 0)))))
; A changed focus alone accepts switching between two existing windows.
(push)
(assert (and creating (= both 2) (= added 0) (= removed 0) (not fresh)))
(check-sat) ; sat
(pop)
; Exactly one additional window, and it must be the selected destination.
(push)
(assert (and accepted creating (or (not fresh) (distinct added 1) (distinct removed 0))))
(check-sat) ; unsat
(pop)
; No creation or disappearance on a cycle.
(push)
(assert (and accepted (not creating) (or fresh (distinct current prior) (> removed 0) (> added 0))))
(check-sat) ; unsat
(pop)
; The stronger predicates still admit real creation and legal cycling.
(push)
(assert (and accepted creating (= prior 1)))
(check-sat) ; sat
(pop)
(push)
(assert (and accepted (not creating) (= prior 3)))
(check-sat) ; sat
(pop)
; A previously hidden window appearing in the inventory defeats the
; inference that Cmd-N created it. The observed transition still holds.
(declare-const hiddenBefore Int)
(push)
(assert (and accepted creating (= hiddenBefore 1) (= (+ prior hiddenBefore) current)))
(check-sat) ; sat
(pop)
; Paste consent binds a generation. A monotone change count and a valid
; generation are assumptions only within the authorization interval.
(declare-const reviewed Int)
(declare-const prepared Int)
(declare-const lastCheck Int)
(declare-const consumed Int)
(assert (<= 0 reviewed prepared lastCheck consumed))
(define-fun permitted () Bool (and (= prepared reviewed) (= lastCheck reviewed)))
(push)
(declare-const during Int)
(assert (and permitted (<= reviewed during lastCheck) (distinct during reviewed)))
(check-sat) ; unsat
(pop)
(push)
(assert (and permitted (distinct consumed reviewed)))
(check-sat) ; sat
(pop)
