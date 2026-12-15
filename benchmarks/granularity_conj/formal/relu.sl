; Formal spec: relu(x) = max(x, 0). One var, max-with-constant.
(set-logic LIA)
(synth-fun relu ((x Int)) Int)
(declare-var x Int)
(constraint (and (>= (relu x) x) (>= (relu x) 0) (or (= (relu x) x) (= (relu x) 0))))
(check-synth)
