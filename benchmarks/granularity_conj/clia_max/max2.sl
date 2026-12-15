(set-logic LIA)

(synth-fun mux_2 ((x Int) (y Int)) Int
)

(declare-var x Int)
(declare-var y Int)

(constraint (and (>= (mux_2 x y) x) (>= (mux_2 x y) y) (or (= x (mux_2 x y))
				(= y (mux_2 x y)))))


(check-synth)

