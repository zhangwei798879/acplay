// 确认 Swift 能 `import ChiakiCore`（模块映射可用）并链接、调用 C 接口。
import ChiakiCore

let err = chiaki_lib_init()
print(err == CHIAKI_ERR_SUCCESS ? "PASS swift import + chiaki_lib_init" : "FAIL swift chiaki_lib_init")
print("chiaki error string:", String(cString: chiaki_error_string(CHIAKI_ERR_SUCCESS)))
exit(err == CHIAKI_ERR_SUCCESS ? 0 : 1)
