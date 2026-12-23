# comandi importanti

`podman-compose -f ./docker-compose.yaml up -d`

- per avviare il container contenente la toolchain LLVM e con la SMR repo dell'host montata dentro

`podman-compose -f ./docker-compose.yaml exec dev bash`

- per entrare nel container (chiamato dev) contenente l'ambiente sopra
- una volta dentro si può rebuildare SMR con i soliti comandi di cmake (configurazione + build con ninja)

## Dettagli su build ed esecuzione

We have three layers for building and running the project

| Layer |	Built by | 	What it contains |	How often |
|-------|------------|-------------------|------------|
| Image smr-dev-upstream | docker build -f docker/DockerfileUpstream docker | Only the toolchain: clang/flang/mlir/cir-translate/lit under /usr/local; LLVM sources in /opt/llvm-project. No SMR code. | Once. Expensive (hours). |
| Container named "dev" | docker compose ... up -d (or podman run) | A running instance of that image, with your repo bind-mounted at /root/smr. | Start/stop freely. |
| SMR build in ./build | cmake + ninja inside a container (or from docker-build.sh script) | build/smr/smr, build/smr-opt/smr-opt. Lives on your host, in the repo. | Every time you edit code (incremental). |

The main files for building and running are:

- `Dockerfile / DockerfileUpstream` = "install the compiler stack". 
    - That is why there is no SMR build step in them: the image is a frozen, reusable environment.
- `docker-compose.yaml` = "start a long-lived container with my repo mounted, so I can work in it". 
    - It does not build SMR. 
    - Its --build flag refers to the toolchain image, not your project.
- `scripts/docker-build.sh` = "run cmake + ninja in a throwaway container". 
    - Convenience for the build step; starts a container from that image and runs cmake + ninja inside it to build SMR
    - it mounts the same repo at the same /root/smr, so it reuses the same build/ as the compose container.
- `scripts/smr-cc` = optional wrapper that lets you use SMR as a compiler (clang → smr → cir-translate → clang) so patterns are applied while building a complete program executable.
- `test/, check-smr` = the lit test suite
    - run with ninja -C build check-smr.
- `scripts/regress.sh` = optional regression harness over the artifacts submodule 
    - (needs git submodule update --init).