#!/bin/bash
set -euo pipefail

cd /tmp
curl -fsSLO https://www.libssh2.org/download/libssh2-1.11.1.tar.gz
echo "d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7  libssh2-1.11.1.tar.gz" | sha256sum -c -
tar xf libssh2-1.11.1.tar.gz
cd libssh2-1.11.1
CFLAGS="-fPIC" ./configure --prefix=/usr/local --enable-static --disable-shared \
    --disable-examples-build --with-openssl
make -j 4
make install

cd /tmp
curl -fsSLO https://github.com/libgit2/libgit2/archive/refs/tags/v1.9.1.tar.gz
echo "14cab3014b2b7ad75970ff4548e83615f74d719afe00aa479b4a889c1e13fc00  v1.9.1.tar.gz" | sha256sum -c -
tar xf v1.9.1.tar.gz
cd libgit2-1.9.1
cmake -B build -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DUSE_SSH=ON \
    -DLIBSSH2_LIBRARY=/usr/local/lib/libssh2.a \
    -DLIBSSH2_INCLUDE_DIR=/usr/local/include \
    -DBUILD_TESTS=OFF \
    -DBUILD_CLI=OFF
cmake --build build --target install -- -j 4
