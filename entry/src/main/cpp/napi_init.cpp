#include "napi/native_api.h"

#include <CryptoArchitectureKit/crypto_common.h>
#include <CryptoArchitectureKit/crypto_mac.h>
#include <CryptoArchitectureKit/crypto_sym_cipher.h>
#include <CryptoArchitectureKit/crypto_sym_key.h>

#include <cstdint>
#include <cstring>
#include <new>
#include <string>
#include <vector>

namespace {

constexpr const char* kOk = "ok";
constexpr const char* kMacFailed = "mac_failed";
constexpr const char* kInvalidCipherFormat = "invalid_cipher_format";
constexpr const char* kInvalidKey = "invalid_key";
constexpr const char* kInvalidKeyLength = "invalid_key_length";
constexpr const char* kNativeError = "native_error";

struct CryptoBlobGuard {
  Crypto_DataBlob blob{nullptr, 0};
  ~CryptoBlobGuard() {
    OH_Crypto_FreeDataBlob(&blob);
  }
};

struct SymKeyGuard {
  OH_CryptoSymKey* key{nullptr};
  ~SymKeyGuard() {
    if (key != nullptr) {
      OH_CryptoSymKey_Destroy(key);
    }
  }
};

struct KeyGenerators {
  OH_CryptoSymKeyGenerator* aes{nullptr};
  OH_CryptoSymKeyGenerator* hmac{nullptr};
  ~KeyGenerators() {
    if (aes != nullptr) {
      OH_CryptoSymKeyGenerator_Destroy(aes);
    }
    if (hmac != nullptr) {
      OH_CryptoSymKeyGenerator_Destroy(hmac);
    }
  }
};

struct DecodedKey {
  SymKeyGuard aes;
  SymKeyGuard hmac;

  void Clear() {
    if (aes.key != nullptr) {
      OH_CryptoSymKey_Destroy(aes.key);
      aes.key = nullptr;
    }
    if (hmac.key != nullptr) {
      OH_CryptoSymKey_Destroy(hmac.key);
      hmac.key = nullptr;
    }
  }
};

/** 固定时间清空原生临时密钥字节，避免过早释放敏感缓冲。 */
void SecureZero(std::vector<uint8_t>& bytes) {
  volatile uint8_t* ptr = bytes.empty() ? nullptr : bytes.data();
  for (size_t i = 0; i < bytes.size(); i++) {
    ptr[i] = 0;
  }
  bytes.clear();
}

void SecureZeroString(std::string& value) {
  if (!value.empty()) {
    volatile char* ptr = &value[0];
    for (size_t i = 0; i < value.size(); i++) {
      ptr[i] = 0;
    }
  }
}

int Base64Value(char ch) {
  if (ch >= 'A' && ch <= 'Z') {
    return ch - 'A';
  }
  if (ch >= 'a' && ch <= 'z') {
    return ch - 'a' + 26;
  }
  if (ch >= '0' && ch <= '9') {
    return ch - '0' + 52;
  }
  if (ch == '+') {
    return 62;
  }
  if (ch == '/') {
    return 63;
  }
  return -1;
}

/** 仅接受标准 Base64 及合法末尾填充，与当前字段密文格式保持一致。 */
bool Base64Decode(const std::string& input, std::vector<uint8_t>& output) {
  output.clear();
  if (input.empty()) {
    return true;
  }
  if ((input.size() % 4) != 0) {
    return false;
  }
  size_t padding = 0;
  if (input[input.size() - 1] == '=') {
    padding++;
    if (input[input.size() - 2] == '=') {
      padding++;
    }
  }
  output.reserve((input.size() / 4) * 3 - padding);
  for (size_t i = 0; i < input.size(); i += 4) {
    const int a = Base64Value(input[i]);
    const int b = Base64Value(input[i + 1]);
    int c = 0;
    int d = 0;
    const bool last = (i + 4 == input.size());
    if (a < 0 || b < 0) {
      output.clear();
      return false;
    }
    if (last && input[i + 2] == '=') {
      if (input[i + 3] != '=') {
        output.clear();
        return false;
      }
      c = 0;
      d = 0;
    } else {
      c = Base64Value(input[i + 2]);
      if (c < 0) {
        output.clear();
        return false;
      }
      if (last && input[i + 3] == '=') {
        d = 0;
      } else {
        d = Base64Value(input[i + 3]);
        if (d < 0) {
          output.clear();
          return false;
        }
      }
    }
    const uint32_t triple = (static_cast<uint32_t>(a) << 18) |
      (static_cast<uint32_t>(b) << 12) |
      (static_cast<uint32_t>(c) << 6) | static_cast<uint32_t>(d);
    output.push_back(static_cast<uint8_t>((triple >> 16) & 0xFF));
    if (!(last && input[i + 2] == '=')) {
      output.push_back(static_cast<uint8_t>((triple >> 8) & 0xFF));
    }
    if (!(last && (input[i + 2] == '=' || input[i + 3] == '='))) {
      output.push_back(static_cast<uint8_t>(triple & 0xFF));
    }
  }
  return true;
}

std::string Base64Encode(const uint8_t* data, size_t length) {
  static const char kTable[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string output;
  if (length == 0) {
    return output;
  }
  output.reserve(((length + 2) / 3) * 4);
  for (size_t i = 0; i < length; i += 3) {
    const uint32_t b0 = data[i];
    const uint32_t b1 = (i + 1 < length) ? data[i + 1] : 0;
    const uint32_t b2 = (i + 2 < length) ? data[i + 2] : 0;
    const uint32_t triple = (b0 << 16) | (b1 << 8) | b2;
    output.push_back(kTable[(triple >> 18) & 0x3F]);
    output.push_back(kTable[(triple >> 12) & 0x3F]);
    output.push_back(i + 1 < length ? kTable[(triple >> 6) & 0x3F] : '=');
    output.push_back(i + 2 < length ? kTable[triple & 0x3F] : '=');
  }
  return output;
}

/** 成功时返回 nullptr；无效输入和原生转换失败使用不同错误码。 */
const char* CreateKeyMaterial(const std::string& encodedKey, const KeyGenerators& generators, DecodedKey& key) {
  key.Clear();
  std::vector<uint8_t> keyBytes;
  if (!Base64Decode(encodedKey, keyBytes) || keyBytes.size() != 64) {
    SecureZero(keyBytes);
    return kInvalidKey;
  }
  Crypto_DataBlob encBlob{keyBytes.data(), 32};
  Crypto_DataBlob macBlob{keyBytes.data() + 32, 32};
  OH_Crypto_ErrCode result = OH_CryptoSymKeyGenerator_Convert(generators.aes, &encBlob, &key.aes.key);
  if (result == CRYPTO_SUCCESS) {
    result = OH_CryptoSymKeyGenerator_Convert(generators.hmac, &macBlob, &key.hmac.key);
  }
  SecureZero(keyBytes);
  if (result != CRYPTO_SUCCESS || key.aes.key == nullptr || key.hmac.key == nullptr) {
    key.Clear();
    return kNativeError;
  }
  return nullptr;
}

/** 仅复用批内最近使用的密钥，引用调用方尚未修改的输入字符串。 */
struct BatchKeyCache {
  DecodedKey key;
  const std::string* encodedKey{nullptr};
  const char* error{nullptr};

  const char* GetError(const std::string& input, const KeyGenerators& generators) {
    if (encodedKey == nullptr || *encodedKey != input) {
      error = CreateKeyMaterial(input, generators, key);
      encodedKey = &input;
    }
    return error;
  }
};

bool ParseCipher(const std::string& encrypted, std::vector<uint8_t>& iv, std::vector<uint8_t>& cipher,
  std::vector<uint8_t>& expectedMac) {
  if (encrypted.size() < 4 || encrypted[0] != '2' || encrypted[1] != '.') {
    return false;
  }
  const size_t first = encrypted.find('|', 2);
  if (first == std::string::npos) {
    return false;
  }
  const size_t second = encrypted.find('|', first + 1);
  if (second == std::string::npos || encrypted.find('|', second + 1) != std::string::npos) {
    return false;
  }
  if (first == 2 || second == first + 1 || second + 1 >= encrypted.size()) {
    return false;
  }
  const std::string ivText = encrypted.substr(2, first - 2);
  const std::string cipherText = encrypted.substr(first + 1, second - first - 1);
  const std::string macText = encrypted.substr(second + 1);
  if (!Base64Decode(ivText, iv) || !Base64Decode(cipherText, cipher) || !Base64Decode(macText, expectedMac)) {
    return false;
  }
  return iv.size() == 16 && !cipher.empty() && (cipher.size() % 16) == 0 && expectedMac.size() == 32;
}

/** 核验 HMAC-SHA256，区分实际校验不匹配与原生 API 执行失败。 */
const char* VerifyMac(const DecodedKey& key, const std::vector<uint8_t>& iv, const std::vector<uint8_t>& cipher,
  const std::vector<uint8_t>& expectedMac) {
  OH_CryptoMac* mac = nullptr;
  if (OH_CryptoMac_Create("HMAC", &mac) != CRYPTO_SUCCESS || mac == nullptr) {
    if (mac != nullptr) {
      OH_CryptoMac_Destroy(mac);
    }
    return kNativeError;
  }
  const char* error = kNativeError;
  CryptoBlobGuard macOutput;
  const char* digestName = "SHA256";
  Crypto_DataBlob digestBlob{reinterpret_cast<uint8_t*>(const_cast<char*>(digestName)), std::strlen(digestName)};
  do {
    if (OH_CryptoMac_SetParam(mac, CRYPTO_MAC_DIGEST_NAME_STR, &digestBlob) != CRYPTO_SUCCESS) {
      break;
    }
    if (OH_CryptoMac_Init(mac, key.hmac.key) != CRYPTO_SUCCESS) {
      break;
    }
    Crypto_DataBlob ivBlob{const_cast<uint8_t*>(iv.data()), iv.size()};
    Crypto_DataBlob cipherBlob{const_cast<uint8_t*>(cipher.data()), cipher.size()};
    if (OH_CryptoMac_Update(mac, &ivBlob) != CRYPTO_SUCCESS ||
      OH_CryptoMac_Update(mac, &cipherBlob) != CRYPTO_SUCCESS) {
      break;
    }
    if (OH_CryptoMac_Final(mac, &macOutput.blob) != CRYPTO_SUCCESS) {
      break;
    }
    if (macOutput.blob.data == nullptr || macOutput.blob.len != expectedMac.size()) {
      break;
    }
    uint8_t difference = 0;
    for (size_t i = 0; i < expectedMac.size(); i++) {
      difference |= macOutput.blob.data[i] ^ expectedMac[i];
    }
    error = difference == 0 ? nullptr : kMacFailed;
  } while (false);
  OH_CryptoMac_Destroy(mac);
  return error;
}

/** 用 libohcrypto 解密单条 AES256-CBC/PKCS7 密文，输出原始明文字节。 */
bool DecryptCipherBytes(const DecodedKey& key, const std::vector<uint8_t>& iv,
  const std::vector<uint8_t>& cipher, std::vector<uint8_t>& plain) {
  plain.clear();
  OH_CryptoSymCipher* cipherCtx = nullptr;
  OH_CryptoSymCipherParams* params = nullptr;
  CryptoBlobGuard plainOutput;
  bool success = false;
  do {
    if (OH_CryptoSymCipherParams_Create(&params) != CRYPTO_SUCCESS || params == nullptr) {
      break;
    }
    Crypto_DataBlob ivBlob{const_cast<uint8_t*>(iv.data()), iv.size()};
    if (OH_CryptoSymCipherParams_SetParam(params, CRYPTO_IV_DATABLOB, &ivBlob) != CRYPTO_SUCCESS) {
      break;
    }
    if (OH_CryptoSymCipher_Create("AES256|CBC|PKCS7", &cipherCtx) != CRYPTO_SUCCESS || cipherCtx == nullptr) {
      break;
    }
    if (OH_CryptoSymCipher_Init(cipherCtx, CRYPTO_DECRYPT_MODE, key.aes.key, params) != CRYPTO_SUCCESS) {
      break;
    }
    Crypto_DataBlob cipherBlob{const_cast<uint8_t*>(cipher.data()), cipher.size()};
    if (OH_CryptoSymCipher_Final(cipherCtx, &cipherBlob, &plainOutput.blob) != CRYPTO_SUCCESS) {
      break;
    }
    if (plainOutput.blob.data != nullptr && plainOutput.blob.len > 0) {
      plain.assign(plainOutput.blob.data, plainOutput.blob.data + plainOutput.blob.len);
    }
    success = true;
  } while (false);
  if (params != nullptr) {
    OH_CryptoSymCipherParams_Destroy(params);
  }
  if (cipherCtx != nullptr) {
    OH_CryptoSymCipher_Destroy(cipherCtx);
  }
  return success;
}

bool GetString(napi_env env, napi_value value, std::string& output) {
  napi_valuetype type = napi_undefined;
  if (napi_typeof(env, value, &type) != napi_ok || type != napi_string) {
    return false;
  }
  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
    return false;
  }
  std::vector<char> buffer(length + 1, '\0');
  size_t copied = 0;
  if (napi_get_value_string_utf8(env, value, buffer.data(), buffer.size(), &copied) != napi_ok) {
    return false;
  }
  output.assign(buffer.data(), copied);
  return copied == length;
}

bool GetStringArray(napi_env env, napi_value value, std::vector<std::string>& output) {
  bool isArray = false;
  if (napi_is_array(env, value, &isArray) != napi_ok || !isArray) {
    return false;
  }
  uint32_t length = 0;
  if (napi_get_array_length(env, value, &length) != napi_ok) {
    return false;
  }
  output.clear();
  output.reserve(length);
  for (uint32_t i = 0; i < length; i++) {
    napi_value element = nullptr;
    if (napi_get_element(env, value, i, &element) != napi_ok) {
      return false;
    }
    std::string item;
    if (!GetString(env, element, item)) {
      return false;
    }
    output.push_back(std::move(item));
  }
  return true;
}

napi_value BuildFlatResult(napi_env env, const std::vector<std::string>& values,
  const std::vector<std::string>& errors) {
  napi_value result = nullptr;
  const size_t count = values.size() + errors.size();
  if (napi_create_array_with_length(env, count, &result) != napi_ok) {
    return nullptr;
  }
  for (size_t i = 0; i < values.size(); i++) {
    napi_value value = nullptr;
    if (napi_create_string_utf8(env, values[i].data(), values[i].size(), &value) != napi_ok ||
      napi_set_element(env, result, static_cast<uint32_t>(i), value) != napi_ok) {
      return nullptr;
    }
  }
  for (size_t i = 0; i < errors.size(); i++) {
    napi_value error = nullptr;
    if (napi_create_string_utf8(env, errors[i].data(), errors[i].size(), &error) != napi_ok ||
      napi_set_element(env, result, static_cast<uint32_t>(values.size() + i), error) != napi_ok) {
      return nullptr;
    }
  }
  return result;
}

napi_value DecryptFields(napi_env env, napi_callback_info info) {
  try {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
      napi_throw_type_error(env, nullptr, "decryptFields requires two arrays");
      return nullptr;
    }
    std::vector<std::string> keys;
    std::vector<std::string> ciphertexts;
    if (!GetStringArray(env, args[0], keys) || !GetStringArray(env, args[1], ciphertexts) ||
      keys.size() != ciphertexts.size()) {
      napi_throw_type_error(env, nullptr, "decryptFields arrays must contain strings of equal length");
      return nullptr;
    }

    KeyGenerators generators;
    if (OH_CryptoSymKeyGenerator_Create("AES256", &generators.aes) != CRYPTO_SUCCESS ||
      OH_CryptoSymKeyGenerator_Create("HMAC|SHA256", &generators.hmac) != CRYPTO_SUCCESS) {
      napi_throw_error(env, nullptr, "native crypto context unavailable");
      return nullptr;
    }

    std::vector<std::string> values;
    std::vector<std::string> errors;
    values.reserve(keys.size());
    errors.reserve(keys.size());
    BatchKeyCache keysCache;
    for (size_t i = 0; i < keys.size(); i++) {
      std::string value;
      std::string error = kOk;
      do {
        if (ciphertexts[i].empty()) {
          break;
        }
        if (const char* keyError = keysCache.GetError(keys[i], generators)) {
          error = keyError;
          break;
        }
        std::vector<uint8_t> iv;
        std::vector<uint8_t> cipher;
        std::vector<uint8_t> expectedMac;
        if (!ParseCipher(ciphertexts[i], iv, cipher, expectedMac)) {
          error = kInvalidCipherFormat;
          break;
        }
        if (const char* macError = VerifyMac(keysCache.key, iv, cipher, expectedMac)) {
          error = macError;
          break;
        }
        std::vector<uint8_t> plain;
        if (!DecryptCipherBytes(keysCache.key, iv, cipher, plain)) {
          error = kNativeError;
          break;
        }
        if (!plain.empty()) {
          value.assign(reinterpret_cast<const char*>(plain.data()), plain.size());
          SecureZero(plain);
        }
      } while (false);
      values.push_back(std::move(value));
      errors.push_back(std::move(error));
    }
    keysCache.key.Clear();
    for (size_t i = 0; i < keys.size(); i++) {
      SecureZeroString(keys[i]);
    }
    napi_value result = BuildFlatResult(env, values, errors);
    for (size_t i = 0; i < values.size(); i++) {
      SecureZeroString(values[i]);
    }
    return result;
  } catch (...) {
    napi_throw_error(env, nullptr, "native decrypt failed");
    return nullptr;
  }
}

napi_value UnwrapCipherKeys(napi_env env, napi_callback_info info) {
  try {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
      napi_throw_type_error(env, nullptr, "unwrapCipherKeys requires two arrays");
      return nullptr;
    }
    std::vector<std::string> baseKeys;
    std::vector<std::string> wrappedKeys;
    if (!GetStringArray(env, args[0], baseKeys) || !GetStringArray(env, args[1], wrappedKeys) ||
      baseKeys.size() != wrappedKeys.size()) {
      napi_throw_type_error(env, nullptr, "unwrapCipherKeys arrays must contain strings of equal length");
      return nullptr;
    }

    KeyGenerators generators;
    if (OH_CryptoSymKeyGenerator_Create("AES256", &generators.aes) != CRYPTO_SUCCESS ||
      OH_CryptoSymKeyGenerator_Create("HMAC|SHA256", &generators.hmac) != CRYPTO_SUCCESS) {
      napi_throw_error(env, nullptr, "native crypto context unavailable");
      return nullptr;
    }

    std::vector<std::string> values;
    std::vector<std::string> errors;
    values.reserve(baseKeys.size());
    errors.reserve(baseKeys.size());
    BatchKeyCache keysCache;
    for (size_t i = 0; i < baseKeys.size(); i++) {
      std::string value;
      std::string error = kOk;
      do {
        if (wrappedKeys[i].empty()) {
          value = baseKeys[i];
          break;
        }
        if (const char* keyError = keysCache.GetError(baseKeys[i], generators)) {
          error = keyError;
          break;
        }
        std::vector<uint8_t> iv;
        std::vector<uint8_t> cipher;
        std::vector<uint8_t> expectedMac;
        if (!ParseCipher(wrappedKeys[i], iv, cipher, expectedMac)) {
          error = kInvalidCipherFormat;
          break;
        }
        if (const char* macError = VerifyMac(keysCache.key, iv, cipher, expectedMac)) {
          error = macError;
          break;
        }
        std::vector<uint8_t> plain;
        if (!DecryptCipherBytes(keysCache.key, iv, cipher, plain)) {
          error = kNativeError;
          break;
        }
        if (plain.size() != 64) {
          error = kInvalidKeyLength;
        } else {
          value = Base64Encode(plain.data(), plain.size());
        }
        SecureZero(plain);
      } while (false);
      values.push_back(std::move(value));
      errors.push_back(std::move(error));
    }
    keysCache.key.Clear();
    for (size_t i = 0; i < baseKeys.size(); i++) {
      SecureZeroString(baseKeys[i]);
    }
    napi_value result = BuildFlatResult(env, values, errors);
    for (size_t i = 0; i < values.size(); i++) {
      SecureZeroString(values[i]);
    }
    return result;
  } catch (...) {
    napi_throw_error(env, nullptr, "native unwrap failed");
    return nullptr;
  }
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"decryptFields", nullptr, DecryptFields, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"unwrapCipherKeys", nullptr, UnwrapCipherKeys, nullptr, nullptr, nullptr, napi_default, nullptr}
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}
EXTERN_C_END

static napi_module g_homoward_crypto_module = {
  1,
  0,
  nullptr,
  Init,
  "homowardencrypto",
  nullptr,
  {0},
};

extern "C" __attribute__((constructor)) void RegisterHomowardCryptoModule(void) {
  napi_module_register(&g_homoward_crypto_module);
}

} // namespace
