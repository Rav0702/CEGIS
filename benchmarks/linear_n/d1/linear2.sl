(set-logic LIA)

(synth-fun linear ((x1 Int) (x2 Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x1 x2 0 (ite CondExpr Start Start) (+ Start Start) (- Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x1 Int)
(declare-var x2 Int)

(constraint (=> (>= x1 0) (= (linear x1 x2) (- x1 x2))))
(constraint (=> (< x1 0) (= (linear x1 x2) (- x1 x2))))

(check-synth)
