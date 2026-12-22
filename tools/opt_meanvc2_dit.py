#!/usr/bin/env python3
"""把 MeanVC2 DiT 里的 DQ+Gemm 改写成 DQ+Transpose+MatMul+Add。

ORT 的 MatMulNBits 融合只会命中 MatMul，不会命中 Gemm，导致 13 个
int8 权重在每次推理前都被 DequantizeLinear 还原成 fp32（A12 上
占掉 DiT 大部分耗时）。拆成 MatMul 后 ORT 自动融合成 MatMulNBits，
数学上与原量化完全等价（仅引入与其余层一致的动态激活量化误差）。
"""
import sys
import onnx
from onnx import helper


def optimize(src: str, dst: str) -> int:
    model = onnx.load(src)
    graph = model.graph
    dq_out = {n.output[0]: n for n in graph.node if n.op_type == "DequantizeLinear"}
    new_nodes = []
    replaced = 0
    for node in graph.node:
        if node.op_type == "Gemm" and node.input[1] in dq_out:
            attrs = {a.name: helper.get_attribute_value(a) for a in node.attribute}
            if (attrs.get("transB", 0) != 1 or attrs.get("alpha", 1.0) != 1.0
                    or attrs.get("beta", 1.0) != 1.0):
                new_nodes.append(node)
                continue
            transpose_out = node.name + "_wT"
            new_nodes.append(helper.make_node(
                "Transpose", [node.input[1]], [transpose_out],
                name=node.name + "_wT_node", perm=[1, 0]))
            matmul_out = node.name + "_mm"
            new_nodes.append(helper.make_node(
                "MatMul", [node.input[0], transpose_out], [matmul_out],
                name=matmul_out))
            new_nodes.append(helper.make_node(
                "Add", [matmul_out, node.input[2]], [node.output[0]],
                name=node.output[0] + "_add"))
            replaced += 1
        else:
            new_nodes.append(node)
    del graph.node[:]
    graph.node.extend(new_nodes)
    onnx.checker.check_model(model, full_check=True)
    onnx.save(model, dst)
    return replaced


if __name__ == "__main__":
    s = sys.argv[1] if len(sys.argv) > 1 else "assets/meanvc2/dit_120ms.onnx"
    d = sys.argv[2] if len(sys.argv) > 2 else s
    print(f"replaced Gemm nodes: {optimize(s, d)}")
