; Sidekick editor protocol. One step, lifted by induction over a nonempty
; UTF-16 payload. Assumes faithful AX replies and a stable owner between
; each final check and its effect. These are model proofs, not OS guarantees.
; z3 -smt2 Tests/LiveEditorInvariants.smt2
(set-logic QF_LIA)
(declare-const start Int)
(declare-const sent Int)
(declare-const total Int)
(declare-const key Int)
(declare-const caret Int)
(define-fun maxInt () Int 9223372036854775807)
(assert (and (<= 0 start) (< start maxInt) (<= total (- maxInt start))
             (<= 0 sent) (< sent total) (<= 1 key) (<= key (- total sent))))
(define-fun next () Int (+ start sent key))
; The next key advances without underflow, overflow or skipping the end.
(push)
(assert (or (<= next (+ start sent)) (> next maxInt) (> next (+ start total))))
(check-sat) ; unsat
(pop)
; A nonnegative caret alone can authorize a post at the wrong position.
(push)
(assert (and (>= caret 0) (< caret maxInt) (distinct caret (+ start sent))))
(check-sat) ; sat
(get-value (start sent total key caret))
; For exact progress the next authorized caret must be the same next
; position obtained by adding this event's width to the previous caret.
(assert (= (+ caret key) next))
(check-sat) ; unsat
(pop)

; A single persistent changed code unit witnesses any unequal prefix.
; A check of the last batch cannot see a change in a previous batch.
(declare-const changed Int)
(declare-const begin Int)
(declare-const end Int)
(assert (and (< 0 begin) (< begin end) (<= end total) (<= 0 changed) (< changed end)))
(define-fun outside ((lo Int) (hi Int)) Bool (or (< changed lo) (>= changed hi)))
(push)
(assert (and (= begin 12) (= end 24) (outside begin end)))
(check-sat) ; sat
(get-value (begin end changed))
(pop)
(push)
(assert (outside 0 end))
(check-sat) ; unsat
(pop)

; Echoes can reenter the client. A changed page or focus at read completion
; must withhold a successful result even with identical inserted text.
(declare-const initial Int)
(declare-const afterRead Int)
(declare-const approved Int)
(declare-const echo Bool)
(assert (and (= initial approved) echo (distinct afterRead approved)))
(check-sat) ; sat, the old pre-read guard is insufficient
(push)
(assert (= afterRead approved))
(check-sat) ; unsat
(pop)
; The stronger safety claim without the stability assumption is false.
; Keep both observations authorized, then let the target change afterward.
(reset)
(set-logic QF_LIA)
(declare-const checkedOwner Int)
(declare-const actualOwner Int)
(assert (and (= checkedOwner 1) (distinct actualOwner checkedOwner)))
(check-sat) ; sat
(get-value (checkedOwner actualOwner))
