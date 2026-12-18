# Troubleshooting

> Errores comunes y soluciones. Si tu problema no está acá, revisá `docker logs umbral` o `journalctl -u umbral` (la app loguea el error exacto).

---

## "Connection refused" al abrir localhost:3000

**Causa:** el container está arrancando o falló.

```bash
docker ps -a | grep umbral
docker logs umbral
```

- Si dice `Exited (1)`, hay un error fatal — pasame el log.
- Si dice `Up ... (health: starting)`, esperá 2-3 segundos.

---

## "404 en /admin"

**Causa:** el container no está corriendo, o estás yendo a la URL equivocada.

```bash
docker ps | grep umbral
curl -I http://localhost:3000/
```

- Si `curl` da 502/503/connection refused, el container está caído.
- Si da 200 pero el browser da 404, puede ser cache del browser — hard refresh (Ctrl+Shift+R).

---

## "Auth no inicializado"

**Causa:** el `config.json` no tiene el campo `auth` (edición manual mal hecha, archivo corrupto).

**Solución A — re-crear la auth con la password actual:**

```bash
# 1. Parar
docker stop umbral

# 2. Editar el config y agregar un auth placeholder (lo regeneramos)
docker run --rm -v umbral-data:/data alpine sh -c \
  "rm /data/config.json"

# 3. Levantar con INITIAL_PASSWORD nuevo
docker compose up -d
# (asegurate de que .env tiene INITIAL_PASSWORD=...)
```

**Solución B — si querés recuperar la config existente:**

1. Parar el container.
2. `docker run --rm -v umbral-data:/data -v $(pwd):/backup alpine cp /data/config.json /backup/`.
3. Editar `/backup/config.json` y agregar:
   ```json
   "auth": {
     "passwordHash": "$2a$12$REEMPLAZAR",
     "csrfToken": "REEMPLAZAR",
     "authEpoch": 0
   }
   ```
4. Pedí a alguien con acceso que te dé un hash bcrypt de la password que quieras, o generá uno con Node:
   ```js
   node -e "require('bcryptjs').hash('mi-password', 12).then(console.log)"
   ```
5. Restaurar: `cp /backup/config.json ...`.
6. Levantar la app.

---

## "config.json está corrupto (JSON inválido)"

**Causa:** corte de luz mientras escribía, edición manual con error de sintaxis.

```bash
docker logs umbral 2>&1 | tail -20
# → "config.json está corrupto (JSON inválido). Reparalo o restaurá el volumen."
```

**Solución A — restaurar de backup** (ver [Backup y restore](./backup.md)):

```bash
docker compose down
docker volume rm umbral-data
docker volume create umbral-data
docker run --rm -v umbral-data:/data -v $(pwd):/backup alpine \
  tar xzf /backup/umbral-data-2024-03-22.tgz -C /data
docker compose up -d
```

**Solución B — borrar el config** (perdés cambios pero conserva assets):

```bash
docker compose down
docker run --rm -v umbral-data:/data alpine sh -c "rm /data/config.json"
docker compose up -d
# La app regenera el config con defaults. Los assets en /data/uploads/ siguen.
```

---

## Olvidé la password

```bash
# 1. Parar
docker stop umbral

# 2. Borrar el config (vas a perder el resto de la config también)
docker run --rm -v umbral-data:/data alpine sh -c "rm /data/config.json"

# 3. Levantar con INITIAL_PASSWORD nuevo
# (asegurá .env: INITIAL_PASSWORD=mi-nueva-password)
docker compose up -d
```

Después andá a `/admin` → **Password** y cambiala a algo memorable.

> **Si tenés un backup reciente** que no querés perder, contactame y vemos cómo resetear la auth dentro del JSON sin perder el resto.

---

## "SESSION_SECRET not set" o `[umbral FATAL]` en logs

**Causa:** `SESSION_SECRET` falta, tiene menos de 16 caracteres, o es uno de los valores de ejemplo conocidos (`change-me-please-this-is-32-chars-or-more` o similar). En producción un valor conocido **se ignora**: la app arranca con un secreto aleatorio, así que las sesiones se pierden en cada reinicio y los seeds TOTP dejan de descifrarse.

Con `docker compose`, si la variable no está definida en `.env`, el compose ni siquiera arranca: `SESSION_SECRET` es obligatoria.

**Solución:**

```bash
# Generar uno fuerte
openssl rand -hex 32

# Ponerlo en .env
echo "SESSION_SECRET=el-que-generaste" >> .env

# Reiniciar
docker compose up -d
```

**Nota:** cambiar el secret invalida todas las sesiones existentes. Es lo correcto.

---

## Después de actualizar me pide login de nuevo

Es esperado. La versión con sesiones por usuario cambió el formato del token de sesión (`v2.…`), así que **todas las sesiones anteriores se invalidan** con la actualización. Logueate de nuevo; no hay que tocar nada más.

Si te pasa **en cada reinicio** del container, el problema es otro: `SESSION_SECRET` falta o es un valor conocido y la app usa uno aleatorio (ver arriba).

---

## Un usuario `editor` / `viewer` no puede guardar ciertas cosas

Es esperado: los roles se aplican en el server. Un `viewer` no puede guardar nada; un `editor` sólo modifica branding, tema, layout, categorías, tarjetas y ventanas de mantenimiento (el resto de las secciones se descarta al guardar). Lo demás (Hardening, features, usuarios, tokens, OIDC, webhooks, icon packs, import) responde `403` si no sos `admin`.

---

## "Otra pestaña o usuario guardó cambios" / `409` al guardar

Otra pestaña u otro usuario guardó después de que abriste el panel. Recargá (los cambios sin guardar se pierden) y volvé a aplicarlos. El panel manda `If-Match` con la versión que editaste para no pisar cambios ajenos.

---

## Rate limit me bloquea a mí mismo

**Causa probable:** estás detrás de un reverse proxy (Caddy/Nginx/Traefik) y **no activaste** `trustForwardedFor` en la app. Todos tus requests llegan con la IP del container y después de unos pocos intentos, el rate limit te bloquea.

**Solución:**

1. `/admin` → **Hardening** → **Red** → ✓ **Confiar en X-Forwarded-For**.
2. **Guardar cambios**.
3. Logout y login de nuevo.

Con la opción activa, la IP se toma de la **derecha** de `X-Forwarded-For` (la entrada que agregó tu proxy). Si hay más de un proxy en la cadena (por ejemplo CDN + Nginx), cargalos en **Proxies confiables** (`security.network.trustedProxies`); si no, todos los requests van a parecer venir del proxy intermedio.

Si **no** estás detrás de un proxy, entonces alguien (o vos) está realmente haciendo muchos intentos. Esperá 60 segundos (default `rateLimitWindowSec`) y vuelve a intentar.

---

## HSTS no aparece en los headers

**Causa:** la app no detecta HTTPS.

**Checklist:**

1. ¿Estás accediendo por `https://`? (HSTS **sólo** se manda en HTTPS.)
   ```bash
   curl -I https://tu-dominio/ | grep -i strict-transport
   ```
2. ¿`BASE_URL` empieza con `https://`?
   ```env
   BASE_URL=https://home.example.com
   ```
3. ¿`trustForwardedFor` está activado y el proxy manda `X-Forwarded-Proto: https`?
4. ¿`cfg.security.headers.hsts` no es `'never'`?

**Test directo sin proxy:**

```bash
# Devuelve 200 sin HSTS si BASE_URL no es https
curl -I http://localhost:3000/ | grep -i strict-transport
# (no aparece, normal)

# Devuelve 200 CON HSTS si BASE_URL=https://...
BASE_URL=https://localhost:3000 pnpm start
# o
curl -I -H "X-Forwarded-Proto: https" http://localhost:3000/ | grep -i strict-transport
```

---

## Los íconos SVG no se ven / se ven raros

**Causa:** DOMPurify (sanitizador) puede romper features complejas de SVG (`<use>`, filtros, foreign objects, scripts, etc).

**Soluciones:**

1. **Subilo como PNG/WebP en vez de SVG.** Más simple, más compatible.
2. **Simplificá el SVG** — sacale `<defs>`, `<filter>`, `<use href="...">` complejos. DOMPurify es conservador.
3. **Si necesitás SVG complejo** y confías en la fuente: `cfg.security.uploads.sanitizeSvg = false`. **No recomendado** salvo que vos generes los SVGs.

---

## Las plantillas de app aparecen sin ícono

**Causa:** Umbral no trae ningún icon pack instalado. Las plantillas del modal
"Nueva tarjeta desde plantilla" referencian íconos de Lucide, así que hasta que
no instales ese pack no hay SVG que mostrar.

**Solución:** instalá el pack desde la pestaña **Íconos** del admin. Después de
instalarlo las plantillas muestran su ícono y las tarjetas nuevas lo guardan.

El admin nunca pide un SVG de un pack que no esté instalado, así que la consola
no debería mostrar `GET /api/icons/lucide/*.svg 404`. Si los ves, la lista de
íconos disponibles quedó desactualizada: recargá el dashboard.

Como el ícono de la plantilla no se puede resolver, la tarjeta se crea **sin**
ícono en vez de guardar una referencia rota. Si instalás el pack más tarde,
elegí el ícono a mano en el editor de la tarjeta.

---

## "Card order" se vuelve raro después de drag-and-drop

**Causa:** bug conocido si arrastrás mientras la app está guardando. (En general, no debería pasar — el form espera el save.)

**Fix:** `/admin` → **Avanzado** → **Recargar** (descarta cambios locales) y volvé a arrastrar.

---

## `Alpine Expression Error: card is not defined` al arrastrar una tarjeta

**Causa:** cuando SortableJS trabaja en modo *fallback* (opción `forceFallback`, o
automáticamente en dispositivos touch) clona la tarjeta arrastrada y la inserta en el DOM.
Ese clon queda fuera del `x-for` de Alpine, así que todos sus bindings (`card.id`,
`isSystemCard(card)`, `resolveIcon(...)`, etc.) explotan con *is not defined*.

**Fix (ya aplicado):** el dashboard usa drag nativo (sin `forceFallback`) y
`src/lib/sortable-guard.ts` marca cualquier clon que SortableJS genere con `x-ignore`,
de modo que Alpine nunca lo inicializa. Si volvés a activar `forceFallback`, mantené el guard.

---

## La página tarda mucho en cargar

**Causa probable:** una o más tarjetas están intentando cargar assets pesados (imágenes de 5MB sin procesar, fonts externos, etc).

**Diagnóstico:**

1. Abrí DevTools (F12) → Network.
2. Identificá el request lento.
3. Si es una imagen, redimensioná la original o dejá que `processImages: true` la optimice.
4. Si es una font de Google, `fontUrl` puede ser lento en ciertas regiones — usá `system-ui`.

---

## "Caddy no arranca, port 80 already in use"

```bash
sudo ss -tlnp | grep :80
# o
sudo lsof -i :80
```

Mata el proceso que está usando el 80 (Apache, Nginx, lighttpd viejos) o cambiá Caddy a otro puerto:

```caddyfile
home.example.com {
    bind 0.0.0.0:8080
    ...
}
```

---

## "ACME challenge failed" con Caddy

Caddy no puede pedir el cert a Let's Encrypt. Diagnóstico:

```bash
# 1. DNS apunta a tu IP pública?
dig +short home.example.com
# → tu.IP.publ.ica

# 2. Puerto 80 abierto?
curl http://tu.IP.publ.ica
# → debería responder Caddy con un redirect a HTTPS

# 3. Logs de Caddy
docker logs umbral-caddy | tail -20
# → debería mostrar el ACME challenge fallando
```

Causas comunes:
- DNS no actualizado (apuntás a la IP vieja).
- Puerto 80 cerrado en el firewall.
- Cloudflare proxy con "Full" en vez de "Full (strict)" — Caddy no puede renovar.
- Otro container/proceso en el puerto 80.

---

## Los assets no se ven después de importar config

**Causa:** el botón **Import** del admin sólo importa el `config.json`, no los archivos de `uploads/`. Si importás en otro server sin copiar `uploads/`, los assets referenciados no existen.

**Solución:**

- **Migración completa:** copiá `data/uploads/` aparte (vía `docker cp` o volume backup) además del config.
- **Re-subir:** andá a `/admin` → **Assets** y re-subí los archivos.

---

## "Cannot find module '@img/sharp-linuxmusl-x64'"

**Causa:** pnpm sólo instala el binario de sharp (`@img/sharp-<os>-<arch>`) de la plataforma donde corre la instalación. La imagen Docker trae el de su plataforma de build (Alpine, `linuxmusl-x64` o `linuxmusl-arm64`); si copiás ese `node_modules` (o uno instalado en otro OS/arch: Windows, RHEL, ARM, etc.) a otra máquina, sharp no encuentra el binario.

**Solución:**

- **Usar la imagen Docker oficial** (se publica para `linux/amd64` y `linux/arm64`, cada una con su binario).
- **O rebuildear la imagen** desde source para tu plataforma (`docker build --platform linux/arm64 .`, por ejemplo). El `Dockerfile` verifica que sharp cargue durante el build.
- **O, en una instalación local, reinstalar las dependencias en la máquina donde corre** (no copiar `node_modules` entre plataformas):
  ```bash
  rm -rf node_modules
  pnpm install --frozen-lockfile
  ```

---

## Healthcheck falla intermitentemente

**Causa:** el healthcheck (`wget http://127.0.0.1:4321/api/health`) es un HEAD-like request. Si el proceso está bajo carga, puede tardar más de 5s.

**Solución:** subí el `timeout` en `docker-compose.yml`:

```yaml
healthcheck:
  test: ["CMD", "wget", "-q", "-O-", "http://127.0.0.1:4321/api/health"]
  interval: 30s
  timeout: 10s     # era 5s
  retries: 3
  start_period: 15s
```

---

## Problema no listado

1. **Logs del container:** `docker logs umbral 2>&1 | tail -50` (o `journalctl -u umbral -n 50`).
2. **Healthcheck manual:** `curl -v http://localhost:3000/api/health`.
3. **Disco lleno:** `df -h` (el container puede haber dejado de escribir el audit log).
4. **Memoria:** `docker stats umbral` (si llegó al límite, OOM killer lo mató — los logs van a decir `Killed`).

Si nada de eso da pistas, abrí un issue con:
- Versión de la app (de `package.json` o el tag de la imagen).
- Output de `docker logs umbral` (al menos las últimas 50 líneas).
- Output de `curl -v http://localhost:3000/api/health`.
- Tu `docker-compose.yml` y `.env` (con secrets redactados).

---

## Ruido en la consola del navegador (dev) que no es de Umbral

Al probar en local (`pnpm dev`) o con extensiones activas, la consola puede mostrar mensajes que **no indican un bug de la app**. Umbral no los genera y no hay nada que corregir en el código del proyecto.

| Mensaje | Origen | Qué hacer |
|---------|--------|-----------|
| `content-script.js` / `UNSUPPORTED_OS` | Extensión del navegador (Cursor, gestor de contraseñas, etc.) | Ignorar, o probar en ventana incógnita sin extensiones |
| `WebSocket connection to 'ws://localhost:4321/?token=…' failed` + *Back-Forward Cache* | Cliente HMR de **Vite** en modo dev; al volver atrás Chrome congela la pestaña y corta el WebSocket | Ignorar en dev; en producción (`pnpm start`) no existe HMR |
| `VM…` / `et.reportAllChanges` / `Cannot read properties of undefined (reading 'startTime')` | Script inyectado por una extensión o por el IDE: `reportAllChanges` es la API de la librería **web-vitals**, que Umbral no usa ni declara como dependencia | Ignorar; el dev toolbar de Astro ya está desactivado |

**Cómo distinguir un error real de Umbral:** el stack trace debe apuntar a archivos del proyecto (`src/…`, `dashboard.astro`, `sortablejs` usado desde el admin). Si el origen es `content-script.js`, `VM…` o solo menciona el WebSocket de Vite, no es un fallo de Umbral.

**Cómo verificarlo vos mismo:** abrí la misma URL en una ventana de incógnito con las extensiones deshabilitadas. Los tres mensajes de arriba desaparecen; lo que quede sí es de la app. Con este método se detectó y corrigió un 404 real de `/favicon.ico` en las páginas públicas (ver abajo).

**Bug real corregido (público):** `/`, `/docs` y demás páginas con `PublicLayout` sólo emitían `<link rel="icon">` cuando había un favicon cargado en **Branding**. Sin él, el browser pedía `/favicon.ico` y logueaba un 404. Ahora el layout cae al `favicon.svg` que trae el proyecto.

**Bug real conocido (admin):** si al arrastrar tarjetas entre grupos o huecos fantasma ves `lastElementChild` en `sortablejs.js`, eso sí es de la app — debería estar resuelto con la reconciliación de Sortable y `sortable-guard.ts`. Hard refresh (Ctrl+Shift+R) después de actualizar.

---

## Login acepta la password pero vuelve al formulario (dev)

**Síntoma:** POST `/api/login` responde 200, pero al ir a `/admin/dashboard` te manda otra vez a `/admin`.

**Causa:** en `pnpm dev` sin `SESSION_SECRET` en `.env`, Vite SSR puede cargar `auth.ts` más de una vez; cada copia generaba un secret distinto (firmaba el login una, verificaba el middleware otra).

**Solución:**

1. Creá `.env` desde `.env.example` y seteá un secret estable:
   ```bash
   cp .env.example .env
   # Editá SESSION_SECRET (32+ chars) e INITIAL_PASSWORD si querés
   ```
2. Reiniciá el dev server (`Ctrl+C` y `pnpm dev`).
3. Hard refresh en el browser.

Desde v1.1.x el fallback de dev también se comparte vía `globalThis.__umbralSessionSecret`, pero **seguimos recomendando `SESSION_SECRET` en `.env`** para dev y producción.
