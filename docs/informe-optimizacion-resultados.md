# Informe de optimización — video_core.vhd (fusionado: estimaciones + resultados reales)

**Proyecto:** fpga-6502-16k — Tang Nano 9K (GW1NR-9C-QFN88P-6): 8.640 LUT4 / 6.693 FF / 36 BSRAM.
**Restricción:** todos los BSRAM ocupados (26/26). Ninguna propuesta añade BSRAM.
**Commits:** base `bd5e160` → optimización aplicada `109fc5f`.
**Fecha:** noviembre de 2026.


> **Actualización:** las conclusiones «FF y CLS son ~1:1», «solo ahorra quitar FF vivos» y «el diseño no acepta añadidos» quedan superadas por la sección 7.

---

## 1. Recursos: antes y después (medido)

| Recurso | `bd5e160` | `109fc5f` | Δ |
|---|---:|---:|---:|
| **CLS** | 4236 / 4320 (98 %) | **4206 / 4320 (98 %)** | **−30** |
| **Register** | 4249 / 6693 | **4218 / 6693** | **−31** |
| Logic | 7265 / 8640 | 7293 / 8640 | +28 |
| BSRAM | 26 / 26 (100 %) | 26 / 26 (100 %) | 0 |

**Conseguido: −31 FF, −30 CLS.**

### Lecciones de la medición

1. **El recurso crítico es CLS, no FF.** Quedan 2445 registros libres; el cuello de botella son las 4320 celdas lógicas.
2. **En GW1N, FF y CLS son ~1:1.** Cada FF vivo consume una CLS. Confirmado: −31 FF → −30 CLS. Reducir registros *vivos* libera CLS.
3. **El código muerto es gratis.** Gowin podaba solo las tablas de demo y los `mod`; quitarlos del fuente ahorró 0 CLS. Solo ahorra quitar registros vivos o reestructurar lógica viva.

---

## 2. Lo aplicado

### 2.1 `coll_flag` de 32 bits → 1 bit sticky ✅ (`109fc5f`, verificado en hardware)

El vector `coll_flag(31 downto 0)` solo alimentaba su OR (`SOLID_HIT`, bit 5 de `$D803`); el CPU nunca lee los flags individuales. Era almacenamiento muerto más un comparador de 32 bits.

```vhdl
-- antes
signal coll_flag : std_logic_vector(31 downto 0) := (others => '0');
solid_hit <= '1' when (coll_flag /= x"00000000") else '0';

-- después
signal solid_hit : std_logic := '0';
if attr_dout(4) = '1' then
    solid_hit <= '1';
end if;   -- se limpia en v_cnt = V_VISIBLE
```

**Ahorro:** 31 FF + árbol OR. **Impacto funcional:** ninguno.

---

## 3. Lo descartado, con evidencia

| # | Propuesta | Veredicto | Motivo |
|---|---|---|---|
| 1 | Quitar ROMs de demo (fases 2 y 3) | ❌ 0 CLS | Gowin ya las podaba (la fase 4 sobreescribe los tiles 0–7). 158 líneas eliminadas, diferencia nula |
| 2 | Paletas 32 → 16 entradas | ⚠️ Reformulada | Rompe bancos separados fondo/sprite. Reformulada como `pal_spr` 16→8 (ver §5) |
| 4 | Quitar sincronizadores doble-flop | ❌ Incorrecta | El CPU corre a **3,375 MHz**, no a 27 MHz. Los sincronizadores son imprescindibles |
| 5 | Repack del line buffer | ⚠️ Revertido | −24 FF pero rompió el verde de los tallos del snake y no se localizó la causa. Se revirtió completo |
| 6 | Shifters de patrón | ⏸️ No intentado | Riesgo medio y sin margen de CLS para iterar |
| 7 | `mod` por slices explícitos | ❌ 0 CLS | Gowin ya lo optimizaba. Solo legibilidad |
| 8 | Quitar split de raster | ⏸️ Pendiente | ~70 CLS, pero es funcionalidad real (parallax). Decisión de producto |

---

## 4. El hallazgo clave: `unPlaced` ≠ falta de registros

`ERROR (PR0003): Failed to place with 'N REG(s) unPlaced'` apareció con 22, 8, 6 y 1 en distintas compilaciones. No es estable ni indica déficit de FF (hay 2445 libres): es **fallo de colocación al 98 % de CLS**. El número reportado es un subproducto del intento.

**Consecuencia probada: el diseño no acepta añadidos.** Tres intentos de color de texto por celda:

| Intento | Mecanismo | Resultado |
|---|---|---|
| A | Bit 7 del tile | ❌ Rompe la fruta: `$80–$FF` son tiles gráficos del Pac-Man, no una copia de fuente |
| B | Bit 2 del atributo, sin alinear | ❌ Selector en celda vecina (`attr_d1` va 1 ciclo por delante de `pat_dout`) → corrompe plano 1 |
| C | Bit 2 del atributo, alineado (`ctxt2`) | ❌ Lógicamente correcto (4215 CLS) pero **cuelga el arranque** en «Montando MicroFS…» (monitor de entonces: MicroFS hasta la v2.9.2; hoy la SD es FAT16/FAT32), determinista |

El intento C es la prueba: 9 CLS extra de lógica determinista no pueden colgar un módulo SPI. Cambió la colocación global y degradó el dominio de la SD.

**Acción antes de tocar lógica:** el P&R de Gowin acepta **seed configurable**. Probar 3–5 seeds del netlist actual: si el intento C arranca con alguno, el problema era colocación, no lógica. Si ninguno arranca, revisar el timing report del dominio SD (¿SDC aplicado a esos relojes?).

---

## 5. Estado real del byte de atributo y plan nuevo

El RTL solo lee 3 bits del atributo: `attr_dout(1:0)` (paleta) y `attr_dout(4)` (sólido). Los bits 2, 3, 5, 6, 7 **llegan a la BSRAM y se descartan**. La doble copia de fuente de `docs/04-MODO-TEXTO.md` tampoco está implementada.

### Plan para crear ~140 CLS de margen (sin perder split ni sprites)

| # | Optimización | Ahorro est. | Riesgo | Estado |
|---|---|---:|---|---|
| N1 | **Mux de color final a 12 bits** (seleccionar `rgb12`, expandir una sola vez al final) | **0 CLS (medido)** | nulo (idéntico funcional) | aplicado solo por legibilidad |
| N2 | **`pal_spr` 16 → 8 entradas** (sprites de 4 a 2 paletas; fondo intacto) | ~96 CLS | bajo (sw re-mapea paletas) | propuesta |
| N3 | Split 3 → 2 bandas | ~70 CLS | funcional | decisión |
| N4 | `NSL` 8 → 6 | ~60–80 CLS (FF **y** comparadores del picker) | funcional | decisión |
| N5 | `font_color` escribible por CPU (registro ya existe, solo exponerlo en `video_bus`) | **medido: +4 CLS** | nulo | ✅ **aplicado ($D818)** |

**N1 — aplicado y MEDIDO: 0 CLS.** Se reescribió el mux final para trabajar en
12 bits (RGB444) y expandir a 24 una sola vez al final:

```vhdl
rgb12 <= pal_bg(15) when margen2 = '1' else
         spr_rgb    when (spr_active = '1') and (spr_prio2 = '0') else
         pal_rgb    when pixcode /= "00" else
         spr_rgb    when spr_active = '1' else
         pal_bg(15);

rgb24 <= rgb12(11 downto 8) & rgb12(11 downto 8) &
         rgb12(7  downto 4) & rgb12(7  downto 4) &
         rgb12(3  downto 0) & rgb12(3  downto 0);
```

Resultado tras compilar: **4206 CLS / 4218 FF, idénticos a antes** (la señal
`bg_rgb24` se eliminó).

**Por qué no ahorra:** los bits repetidos son cableado y el sintetizador ya
reconocía que `expand(a) vs expand(b)` equivale a `expand(a vs b)`. Es decir,
**Gowin ya aplicaba N1 por su cuenta**. Se mantiene el cambio por legibilidad.

### Regla confirmada tres veces

| Propuesta | Estimación | Medido | Naturaleza |
|---|---:|---:|---|
| Quitar ROMs demo (#1) | 150–300 LUT | **0** | lógica combinacional |
| `mod` → slices (#7) | 0–20 LUT | **0** | lógica combinacional |
| N1 mux 12 bits | 40–60 CLS | **0** | lógica combinacional |
| `coll_flag` → 1 bit | ~31 FF | **−31 FF / −30 CLS** | **registros vivos** |

**Solo ahorra quitar FF vivos** (o reestructurar estructuras de registros, como el
line buffer o los bancos de paleta). Toda propuesta basada en «quitar LUTs» o
«simplificar lógica combinacional» dará 0: el sintetizador ya lo hace.

Con **N2** (~96 FF de paleta de sprite) se reintenta el intento C (color de texto
por celda vía bit 2 del atributo, alineado con `ctxt2`), verificando con varios
seeds. **N5** queda como alternativa de color de texto *global* a coste cero si el
por-celda sigue sin entrar.

---

## 6. Historial de commits

| Commit | Contenido |
|---|---|
| `bd5e160` | Base original que funciona |
| `ac34350` | Arreglo del mapa de caracteres de la fuente C64 (`.` salía como `M`) |
| `109fc5f` | `coll_flag` → 1 bit sticky (−31 FF, −30 CLS) |

---

## 7. OAM y line buffer en RAM distribuida

| Recurso | Antes | Solo OAM | OAM + line buffer |
|---|---:|---:|---:|
| Logic | 7233 | 5043 | **4606** |
| Register | 4224 | 2656 | **2318** |
| RAM16 | 126 | 32 | **41** |
| CLS | 4208 (98 %) | 3509 (82 %) | **3138 (73 %)** |
| BSRAM | 26 / 26 | 26 / 26 | 26 / 26 |

Fmax estimado por Gowin del dominio de 27 MHz: de 22,8 a 39,3 MHz (SDC vacío).

- **OAM:** el array lineal de 160 bytes se sintetizaba duplicado (~1800 FF más
  120 RAM16). Ahora hay un banco de 32 entradas por campo y una copia por puerto.
- **Line buffer:** una resta por sprite en vez de dos comparadores; los datos
  que no se comparan salen de RAM16.

**Verificación:** las fórmulas se comprobaron exhaustivamente y el prototipo se
probó en la placa (más de 8 sprites por línea, colisión, escala 2x y flips, SD).
Simulación ciclo a ciclo (GHDL 6.0.0) de `video_core` contra el RTL anterior:
4.499.139 ciclos de 27 MHz con RGB, sincronismos, STATUS y BUSY idénticos, con
sprites y escrituras aleatorias, setup y reset. Un error introducido a propósito
(FLIP_Y de un sprite) sí se detectó. No se simuló el resto de la placa ni las
direcciones de OAM mayores de 159.

## 8. Transparencia entre sprites y 12 sprites por línea

| Recurso | §7 | + transparencia | + 12 por línea |
|---|---:|---:|---:|
| Logic | 4606 | 4708 | **4785** |
| Register | 2318 | 2387 | **2460** |
| CLS | 3138 | 3209 | **3285 (77 %)** |
| BSRAM | 26 / 26 | 26 / 26 | 26 / 26 |
| Fmax 27 MHz | 39,3 | 33,1 | 33,2 |

Columnas 2 y 3 con `Place_Option = 1` (ver Tips 4.4b).

**Verificación:** 4.499.139 ciclos con píxeles y STATUS idénticos a un modelo VHDL
independiente, y 4 escenas estáticas idénticas al modelo del Apéndice B del manual.
Probado en la placa con `demo_spr12`.

## 9. Banco de patrones de sprite de 64 a 128

`spr_arr` pasa de 512×16 a 1024×16 (sigue en un BSRAM de 18 Kbit), el campo
TILE del OAM (`oa_t`) a 7 bits y la entrada del line buffer (`lb_pay`) a 18 bits.

| Recurso | 64 patrones | 128 patrones |
|---|---:|---:|
| Logic | 5315 | **5316 (62 %)** |
| RAM16 | 45 | 45 |
| CLS | 3552 (83 %) | **3535 (82 %)** |
| BSRAM | 19 / 26 | 19 / 26 |
| Fmax `pix` (27 MHz) | 34,2 | **35,5** |

Sin slack negativo en ningún reloj. Las RAM16 no crecen porque se agrupan en
bloques de 4 bits: 6 y 7 bits ocupan lo mismo, y 17 y 18 también. La mejora de
CLS y Fmax es ruido del place & route.

**Verificación:** probado en la placa con el bitstream de este build.

## 10. Paletas en RAM16, 8+8 paletas y atributo de tile completo

Tres fases, compiladas por separado:

1. **Paletas en RAM16** (`syn_ramstyle = "distributed_ram"`) y `BG_COLOR` en una copia
   de 12 bits, porque cada banco de RAM16 tiene un solo puerto de lectura.
2. **8+8 paletas**: `pal_bg`/`pal_spr` de 16 a 32 entradas, `PAL_PTR` de 5 a 6 bits
   (0-31 igual que antes; 32-47 fondo 4-7, 48-63 sprite 4-7). Las paletas 4-7 arrancan
   como copia de las 0-3. Paleta de fondo = atributo bits 2:0; de sprite = FLAGS
   bit 3 + bits 1:0 (el line buffer pasa de 18 a 19 bits).
3. **Atributo de tile**: `FLIP_Y` (bit 6) al formar `pat_addr`, `FLIP_X` (bit 5) al
   extraer el píxel, y `PRIO` de celda (bit 7) en el mux de color. `attr_d1` lleva el
   byte entero alineado con `pat_dout`.

| Recurso | §9 (128 patrones) | Fase 1 (RAM16) | Fases 2+3 |
|---|---:|---:|---:|
| Logic | 5316 | 5187 | **5306 (62 %)** |
| Register | 2734 | 2734 | **2743** |
| RAM16 | 45 | 45 | **51** |
| CLS | 3535 (82 %) | 3479 (81 %) | **3541 (82 %)** |
| BSRAM | 19 / 26 | 19 / 26 | 19 / 26 |
| Fmax `pix` (27 MHz) | 35,5 | 35,3 | **36,0** |

Sin slack negativo y sin latches. Gowin ya metía las paletas en RAM16 antes de la
fase 1: lo que ahorró esa fase fue quitar la segunda lectura (la de `BG_COLOR`). Por
eso duplicar las paletas solo cuesta 6 RAM16.

**Verificación (GHDL 6.0, `video_core` completo con un stub de `hdmi_phy`):**

- **Compatibilidad:** core anterior contra core nuevo con un programa "antiguo"
  (atributos sin los bits 2/5/6/7, FLAGS sin el bit 3): salida TMDS (vídeo y audio),
  `STATUS` y `setup_busy` idénticos en 1,6 millones de ciclos con dos semillas.
- **Metamórfica:** dos copias del core nuevo, una con la función nueva y otra que
  obtiene la misma imagen con los medios antiguos. Idénticas en 1,2 millones de ciclos
  por modo:
  - flips: A con `FLIP_X|FLIP_Y`, B con los patrones volteados;
  - paletas: A con las paletas 4-7, B con las 0-3 cargadas con los mismos colores;
  - prioridad: A con `PRIO` de celda y sprites `PRIO=0`, B sin `PRIO` de celda y
    sprites `PRIO=1`.
- **Mutantes:** quitar `FLIP_X`, `FLIP_Y`, el bit alto de paleta de fondo o de sprite,
  la escritura en las paletas altas o el `PRIO` de celda hace fallar su prueba.

Dos trampas del banco de pruebas, para no repetirlas:

- El reloj del core (`clk_27` → stub → `clk_pixel`) llega unos deltas tarde: los
  estímulos deben cambiar en el **flanco de bajada**, o el core mezcla la dirección
  nueva con el `oam_we` viejo (una escritura de atributo acababa en la OAM).
- La memoria no escrita vale `'U'` en GHDL: con patrones `'U'` el índice de paleta es
  indefinido. Hay que escribir todos los patrones antes de comparar.

**Pendiente:** probar en la placa con `examples/novedades` de la librería cc65.

## 11. 512 tiles de fondo y 256 patrones de sprite

- **Fondo:** `pat_arr` pasa de 2048×16 a 4096×16 (2 bancos). El banco de cada celda
  es el **bit 3 del atributo** (el último que quedaba libre; se prefirió a una paleta
  de 4 bits). Se aplica al formar `pat_addr`, en el mismo ciclo que `FLIP_Y`. Al
  escribir, el banco es el **bit 4 de `$D801`** en el área `10` (`$90`/`$B0`), nueva
  señal `vid_bank` de `video_bus`. La init y el setup solo escriben el banco 0.
- **Sprites:** `spr_arr` pasa de 1024×16 a 2048×16; el TILE de la OAM (`oa_t`) de 7 a
  8 bits y el line buffer de 19 a 20 bits. La dirección ya tenía los 11 bits en `$D801`.

| Recurso | §10 (8+8 paletas) | 512 tiles + 256 sprites |
|---|---:|---:|
| Logic | 5306 | **5277 (62 %)** |
| Register | 2743 | **2745** |
| RAM16 | 51 | **51** |
| CLS | 3541 (82 %) | **3522 (82 %)** |
| BSRAM | 19 / 26 | **22 / 26** |
| Fmax `pix` (27 MHz) | 36,0 | **37,0** |

Sin slack negativo y sin latches. Las RAM16 no crecen (`oa_t` de 7 a 8 bits y
`lb_pay` de 19 a 20 caben en los mismos bloques de 4 bits); la bajada de CLS es ruido
del place & route.

**Verificación (GHDL):**

- **Compatibilidad** contra el core de HEAD (4+4 paletas, 256 tiles, 128 sprites),
  con un programa "antiguo": atributos sin los bits 2/3/5/6/7, FLAGS sin el bit 3,
  TILE sin el bit 7 y patrones de sprite 0-127. 0 diferencias en 1,6 millones de
  ciclos con dos semillas. El core viejo usa su propia `video_vram` de HEAD.
- **Metamórfica**, dos modos nuevos (1,2 millones de ciclos cada uno, 0 diferencias):
  - banco: A con celdas `BANK1` y patrones escritos en el banco 1; B con las mismas
    imágenes en el banco 0;
  - sprites: A con TILE 128-255 y patrones en 1024-2047; B con TILE 0-127.
  Los tres modos anteriores (flips, paletas, prioridad) siguen en 0 diferencias.
- **Mutantes:** ignorar el banco al leer o al escribir, el bit 7 de TILE o el bit
  alto de la dirección de patrón de sprite hace fallar su prueba.

**Pendiente:** probar en la placa con `examples/bancos` de la librería cc65.
