#!/bin/zsh

cd -- "${0:A:h}" || exit 1

if ! make -s; then
    print -u2 "빌드에 실패했습니다. 위 오류를 확인하세요."
    read -r "?Enter를 눌러 종료하세요."
    exit 1
fi

exec ./port-manager
