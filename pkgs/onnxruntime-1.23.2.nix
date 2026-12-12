{ lib, stdenvNoCC, fetchurl, unzip }:
stdenvNoCC.mkDerivation {
  pname = "onnxruntime";
  version = "1.23.2";
  src = fetchurl {
    url = "https://files.pythonhosted.org/packages/ef/88/9cc25d2bafe6bc0d4d3c1db3ade98196d5b355c0b273e6a5dc09c5d5d0d5/onnxruntime-1.23.2-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl";
    sha256 = "0xwv3sh6b3dahnn9jbnmw5pphgz8xnzc2yy2a3p9ng4fgzklm6qg";
  };
  nativeBuildInputs = [ unzip ];
  unpackPhase = "unzip -q $src";
  installPhase = ''
    mkdir -p $out/lib
    cp onnxruntime/capi/libonnxruntime.so.1.23.2 $out/lib/
    ln -s libonnxruntime.so.1.23.2 $out/lib/libonnxruntime.so
  '';
  meta = {
    description = "ONNX Runtime 1.23.2 CPU shared library from the manylinux wheel";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
  };
}
