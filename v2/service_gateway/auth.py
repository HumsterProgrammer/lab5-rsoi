import os
import jwt
from jwt import PyJWKClient
from functools import wraps
from flask import request, jsonify

# URL для получения метаданных OIDC
KEYCLOAK_BASE = os.environ.get("KEYCLOAK_URL", "http://keycloak.local")
REALM = os.environ.get("KEYCLOAK_REALM", "rsoi")
ISSUER = f"{KEYCLOAK_BASE}/realms/{REALM}"
JWKS_URI = f"{ISSUER}/protocol/openid-connect/certs"

# PyJWKClient кэширует ключи и автоматически обновляет их при смене kid
# Это удовлетворяет требованию "запрос к IdP делать не нужно" после старта
jwks_client = PyJWKClient(JWKS_URI, cache_keys=True, lifespan=300)

def token_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        auth_header = request.headers.get("Authorization")
        if not auth_header or not auth_header.startswith("Bearer "):
            return jsonify({"message": "Missing or invalid Authorization header"}), 401

        token = auth_header.split(" ")[1]
        try:
            # Получаем ключ для проверки подписи
            signing_key = jwks_client.get_signing_key_from_jwt(token)

            # Декодируем и валидируем токен
            payload = jwt.decode(
                token,
                signing_key.key,
                algorithms=["RS256"],
                issuer=ISSUER,
                options={"verify_aud": False}, # Keycloak access_token может не иметь aud
            )
        except jwt.ExpiredSignatureError:
            return jsonify({"message": "Token expired"}), 401
        except jwt.InvalidTokenError as e:
            return jsonify({"message": f"Invalid token: {e}"}), 401
        except Exception:
            return jsonify({"message": "Unable to validate token"}), 401

        # Сохраняем payload в request для дальнейшего использования
        request.jwt_payload = payload
        return f(*args, **kwargs)
    return decorated
