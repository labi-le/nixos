{
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  rocmPackages,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "phenex";
  version = "0.1.0";
  src = fetchFromGitHub {
    owner = "labi-le";
    repo = "phenex";
    rev = "eeba22bfbc255f174d524f925561b2cbdfd08a4f";
    hash = "sha256-ImF4f4GdSYSXBQfDGkq6DuDr0Y1YC43JmKBrPD8S2IM=";
  };
  nativeBuildInputs = [
    cmake
    ninja
  ];
  buildInputs = with rocmPackages; [
    clr
    hipblas
    rocblas
  ];
  cmakeFlags = [
    "-DCMAKE_BUILD_TYPE=Release"
    "-DBUILD_SHARED_LIBS=OFF"
    "-DGGML_HIP=ON"
    "-DGGML_HIP_GRAPHS=OFF"
    "-DGGML_CUDA_GRAPHS=OFF"
    "-DGGML_CCACHE=OFF"
    "-DGGML_NATIVE=OFF"
    "-DAMDGPU_TARGETS=gfx1031"
    "-DCMAKE_HIP_ARCHITECTURES=gfx1031"
    "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
  ];
  installPhase = ''
    runHook preInstall
    install -Dm755 phenex "$out/bin/phenex"
    runHook postInstall
  '';
  meta = {
    description = "Qwen3-TTS speech synthesis server for HIP";
    homepage = "https://github.com/labi-le/phenex";
    mainProgram = "phenex";
  };
})
