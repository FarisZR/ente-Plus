# Ente's web image plus what a browser needs to search in the worker's scenes.
# Build web/Dockerfile as ente-plus/web:base first.
FROM busybox AS scene-text
WORKDIR /scene-text
ADD --checksum=sha256:bdccdb9fbb9ab537247c0c734e9b1d2b1b338b4f2a09faa58f0dc1cfa27c312c \
    https://registry.npmjs.org/onnxruntime-web/-/onnxruntime-web-1.31.1.tgz ort.tgz
RUN tar xzf ort.tgz --strip-components=2 package/dist/ort.wasm.min.mjs \
    package/dist/ort-wasm-simd-threaded.mjs package/dist/ort-wasm-simd-threaded.wasm && \
    rm ort.tgz && chmod 644 *
# The same files as in rust/crates/ml/src/assets.rs.
ADD --chmod=644 --checksum=sha256:5ce92ef09a9c1b8aa0502d58fa8bc59216f6bea4198d1d8d8be7fb9b81de1455 \
    https://github.com/FarisZR/ente-Plus/releases/download/scene-text-1/siglip2-so400m-text-q4.onnx ./
ADD --chmod=644 --checksum=sha256:34daf0a76c6d7c839e22757004e84fcf8ae7c4674cd778c9511e506a17fa1124 \
    https://github.com/FarisZR/ente-Plus/releases/download/scene-text-1/siglip2-so400m-text-q4.onnx.data ./
ADD --chmod=644 --checksum=sha256:a02ce5ace202ad45943737fd86eb932d3be003d5e3a2b8ece71b02afe41e8096 \
    https://github.com/FarisZR/ente-Plus/releases/download/scene-text-1/siglip2-words.txt ./

FROM ente-plus/web:base
COPY --from=scene-text /scene-text /out/photos/scene-text
# Nginx does not read files as root.
RUN su -s /bin/sh nginx -c 'cat /out/photos/scene-text/*' > /dev/null
COPY plus.conf /etc/nginx/conf.d/
