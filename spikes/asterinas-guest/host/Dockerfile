# Origin: wanda
# A disposable stand-in for the server: containerd, QEMU and the Kata test.
# containerd and QEMU are pinned to the exact versions of the recorded run: once Ubuntu replaces
# them the build fails, and the run has to be repeated and recorded with the new ones.
FROM ubuntu@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    busybox-static ca-certificates containerd=2.2.2-0ubuntu1.2 procps qemu-system-x86=1:10.2.1+ds-1ubuntu3.4 seabios zstd \
    && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 entry.sh kata-test.sh /spk02/
CMD ["/spk02/entry.sh"]
