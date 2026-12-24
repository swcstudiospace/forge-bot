# Origin: forge
# A disposable stand-in for the server: containerd, QEMU and the Kata test.
FROM ubuntu@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    busybox-static ca-certificates 'containerd=2.2.*' procps 'qemu-system-x86=1:10.2.*' seabios zstd \
    && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 entry.sh kata-test.sh /spk02/
CMD ["/spk02/entry.sh"]
