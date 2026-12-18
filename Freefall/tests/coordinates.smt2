; Sidekick/Freefall planner grid model. Integer dimensions, exact math.
; grid_to_px(k, n) = clamp(0,n-1, floor(k*n/1000)).
; Check counterexample to legacy 999 cap, bounds, endpoints, monotonicity,
; and nearest-grid round trips for all 1..1280 pixel frame dimensions.
(set-logic QF_NIA)
(set-option :timeout 15000)
(define-fun px ((k Int) (n Int)) Int
  (let ((q (div (* k n) 1000))) (ite (< q 0) 0 (ite (< q n) q (- n 1)))))
(declare-const n Int)
(declare-const k Int)
(declare-const j Int)
(assert (> n 0))
(assert (and (<= 0 k) (<= k 1000)))
(push)
(assert (= n 1280))
(assert (distinct (px 999 n) (- n 1)))
(check-sat) ; sat
(get-value ((px 999 n) (px 1000 n)))
(pop)
(push)
(assert (or (< (px k n) 0) (>= (px k n) n)
            (distinct (px 0 n) 0) (distinct (px 1000 n) (- n 1))))
(check-sat) ; unsat
(pop)
(push)
(assert (and (<= k j) (<= j 1000) (> (px k n) (px j n))))
(check-sat) ; unsat
(pop)
; j is the source pixel. Allow either nearest integer on a tie.
(push)
(assert (and (<= n 1280) (<= 0 j) (< j n)))
(define-fun err () Int (* 2 (- (* k n) (* j 1000))))
(assert (and (<= (- n) err) (<= err n)))
(assert (or (< (px k n) (- j 1)) (> (px k n) (+ j 1))))
(check-sat) ; unsat
(pop)
