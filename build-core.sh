set -eu
cmake -S core -B core/build -DCMAKE_BUILD_TYPE=Release > /dev/null
cmake --build core/build --config Release --target daukle --parallel 3 | tail -3
./daukle --version
