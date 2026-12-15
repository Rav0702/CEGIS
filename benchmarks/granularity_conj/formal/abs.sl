; Formal spec: absolute value. Implication constraints, relational.
(set-logic LIA)
(synth-fun absv ((x Int)) Int)
(declare-var x Int)
(constraint (and (>= (absv x) 0) (=> (>= x 0) (= (absv x) x)) (=> (< x 0) (= (absv x) (- x)))))
(check-synth)
