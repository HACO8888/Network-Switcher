# 現成的跳板:只有 sshd 與 python3。給沒辦法跑 setup-relay.sh 的地方用 ——
# Windows、NAS、或任何不想動到主機本身設定的情況。用法見 docs/relay-host-setup.md。
FROM alpine:3.22
RUN apk add --no-cache openssh-server python3 && \
    adduser -D -s /bin/sh relay && \
    # adduser 建出來的帳號是「鎖住」的,sshd 會連金鑰登入一起拒絕。換成一個不可能符合的雜湊:
    # 沒有任何密碼登得進來,但帳號不算被鎖。
    sed -i 's/^relay:!/relay:*/' /etc/shadow && \
    mkdir -p /data
COPY sshd_config /etc/ssh/sshd_config
COPY wsl.conf /etc/wsl.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh
VOLUME /data
EXPOSE 22
HEALTHCHECK --interval=30s --timeout=5s CMD nc -z 127.0.0.1 "${PORT:-22}" || exit 1
ENTRYPOINT ["/entrypoint.sh"]
