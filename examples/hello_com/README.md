# hello_com

`hlcc -com` で作る MSX-DOS の `.COM` の例です。`printf`、`puts`、long が使えます（[docs/11](../../docs/11-c-frontend.md)）。

```sh
hlcc -com hello.c          # hello.com（0x100 から）
hlcc -com hello.c --run    # 内蔵のエミュレータで走らせる
```

実機やエミュレータでは、MSX-DOS のディスクに `hello.com` を入れ、`A>` で `hello` と打ちます。
