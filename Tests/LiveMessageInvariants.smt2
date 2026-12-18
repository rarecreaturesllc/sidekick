; Model LiveControlQuery.besideMessage in 1/64 pt units, increasing y downward.
; Rectangles are finite, with exact integer edges. This does not prove AX
; ownership, timing, floating-point conversion or the visible effect of a press.
(set-logic QF_LIA)
(declare-const wx Int)
(declare-const wy Int)
(declare-const ww Int)
(declare-const wh Int)
(declare-const mx Int)
(declare-const my Int)
(declare-const mw Int)
(declare-const mh Int)
(declare-const bx Int)
(declare-const by Int)
(declare-const bw Int)
(declare-const bh Int)
(declare-const dx Int)
(declare-const dy Int)
(define-fun below ((x Int) (y Int) (m Int) (n Int) (b Int) (c Int)) Bool
  (and (>= ww 64) (>= wh 64) (>= mw 64) (>= mh 64) (>= bw 64) (>= bh 64)
       (<= x m) (<= y n) (<= (+ m mw) (+ x ww)) (<= (+ n mh) (+ y wh))
       (<= x b) (<= y c) (<= (+ b bw) (+ x ww)) (<= (+ c bh) (+ y wh))
       (<= m b) (<= (+ b bw) (+ m mw))
       (<= (+ n mh) c) (<= c (+ n mh 1536)) (<= c (+ n mh bh))))
(define-fun valid () Bool (below wx wy mx my bx by))
; Moving a desktop cannot qualify or disqualify a button on it.
(push)
(assert (distinct valid (below (+ wx dx) (+ wy dy) (+ mx dx) (+ my dy) (+ bx dx) (+ by dy))))
(check-sat) ; unsat
(pop)
; The button center is strictly inside the host and strictly below the editor,
; even if the button's top edge touches its lower edge. Compare doubled points.
(push)
(assert valid)
(define-fun cx () Int (+ (* 2 bx) bw))
(define-fun cy () Int (+ (* 2 by) bh))
(assert (or (<= cx (* 2 wx)) (>= cx (* 2 (+ wx ww)))
            (<= cy (* 2 wy)) (>= cy (* 2 (+ wy wh))) (<= cy (* 2 (+ my mh)))))
(check-sat) ; unsat
(pop)
; Concrete Above layout. The model point (335,415) was inside the field.
(push)
(assert (= wx 0)) (assert (= wy 0)) (assert (= ww 65536)) (assert (= wh 49152))
(assert (= mx 19431)) (assert (= my 26014)) (assert (= mw 30333)) (assert (= mh 2816))
(assert (= bx 19431)) (assert (= by 29246)) (assert (= bw 5849)) (assert (= bh 2112))
(assert valid)
(assert (and (< mx (* 335 64) (+ mx mw)) (< my (* 415 64) (+ my mh))))
(check-sat) ; sat
(assert (< by (* 415 64) (+ by bh)))
(check-sat) ; unsat
(pop)
; Filtering unsafe or distant twins before counting can manufacture uniqueness.
; Partition visible names into eligible and rejected peers.
(declare-const good Int)
(declare-const rejected Int)
(assert (and (>= good 0) (>= rejected 0) (> (+ good rejected) 1)))
(push)
(assert (= good 1))
(check-sat) ; sat
(get-value (good rejected))
(pop)
(assert (= (+ good rejected) 1))
(check-sat) ; unsat
