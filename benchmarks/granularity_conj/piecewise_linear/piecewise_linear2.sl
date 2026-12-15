(set-logic LIA)

(synth-fun pwlinear ((x Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x 2 8 10 (ite CondExpr Start Start) (+ Start Start) (- Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x Int)

(constraint (and (=> (< x 10) (= (pwlinear x) (+ x 8))) (=> (>= x 10) (= (pwlinear x) (+ x 2)))))

(check-synth)
