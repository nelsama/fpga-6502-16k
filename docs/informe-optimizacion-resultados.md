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

## 12. 16 sprites por línea, tabla de scroll por línea y OAM sombra

Tres fases, compiladas por separado (bitstream de cada una guardado aparte):

- **A) 16 sprites por línea:** `NSL` de 12 a 16 y `lb_n` de 4 a 5 bits. El line
  buffer (`lb_pay`) ya tenía 16 entradas; crecen los registros por hueco (X, escala,
  máscara de opacidad) y los comparadores del selector.
- **B) Tabla de scroll por línea** (`$D819`-`$D81C`): `lstab`, 2 × 256 entradas de 11
  bits en un BSRAM. En `H_TOTAL-4`/`-3` se leen X e Y de la línea lógica siguiente y en
  `H_TOTAL-1` se cargan en `scroll_x`/`scroll_y`, después de las bandas (la tabla gana en
  su eje). Escritura por `video_bus` con el mismo cruce por toggle que la paleta.
- **C) OAM sombra** (`$D900`-`$D99F` + `$D81D`, lectura y escritura): un BSRAM de doble
  reloj en `video_bus` (256 × 8, se usan 160). Puerto A en `clk_sys` con la dirección del
  CPU directa, como la ROM: escribe en cada flanco mientras el CPU escribe (como los
  registros de scroll, así `INC`/`DEC` dejan el valor nuevo) y la lectura registrada a
  mitad del ciclo sale por `cpu_data_out` y `Data_bus_mux` (flanco de bajada), el mismo
  camino que `STATUS`. Modo "normal" del BSRAM: el DPB de Gowin no admite read-first
  (error PA2122). Puerto B en `clk_vid` para la copia. Escribir `$D81D`
  cambia un toggle que cruza a `clk_vid` y deja una copia pendiente. `video_core` la
  hace al empezar el VBLANK (`v_cnt = 480`, `h_cnt = 0`, con `init_done`): 160 ciclos de
  27 MHz (~6 µs), leyendo la sombra con un ciclo de latencia y escribiendo la OAM por un
  mux delante de su puerto de escritura (la copia tiene prioridad sobre el CPU). No
  toca la dirección ni `r_w` del CPU: la lectura usa el mux de datos que ya existía.

**Primer intento de C: DMA maestro de bus (descartado).** `src/oam_dma.vhd` congelaba
el 6502 (`enable` de `cpu65xx` por el puerto `rdy` de `A6502`) y copiaba 160 bytes de
la RAM por el puerto indirecto (483 ciclos, ~143 µs). Pasaba la simulación con el CPU
real, pero **en la placa no arrancaba** (pantalla azul, sin UART). Bisección en la
placa: A y B arrancan; sin el `enable`, sin el triestado del dato y con el disparo
movido a `$D81F` tampoco arranca; **quitando solo el mux de `addr_bus`/`r_w`
(seleccionado por `dma_busy`) sí arranca**, aunque el DMA no se dispare nunca. Timing
y warnings iguales en los dos casos; la causa exacta no se encontró. Se sustituyó por
la OAM sombra, que deja el bus del CPU como estaba. El módulo quedó fuera del proyecto.

| Recurso | §11 (512 tiles) | A (16/línea) | B (+ tabla) | C (+ sombra) |
|---|---:|---:|---:|---:|
| Logic | 5277 | 5354 | 5468 | **5546 (65 %)** |
| Register | 2745 | 2818 | 2917 | **2949 (44 %)** |
| RAM16 | 51 | 51 | 51 | 51 |
| CLS | 3522 (82 %) | 3622 (84 %) | 3651 (85 %) | **3636 (85 %)** |
| BSRAM | 22 / 26 | 22 / 26 | 23 / 26 | **24 / 26** |

Sin slack negativo y sin latches. Fmax final: `pix` 30,4 MHz (necesita 27), `cpuclk`
27,5 MHz (3,375), `sysclk` 29,0 MHz (6,75).

**Verificación (GHDL):**

- **Compatibilidad** contra el core de HEAD (512 tiles, 12 por línea), con como mucho
  11 sprites activos, tabla apagada y sin usar la sombra: 0 diferencias en 1 millón de
  ciclos (602.172 cambios de TMDS comparados), también con la sombra ya añadida.
  Con 12 en una línea el `OVERFLOW` viejo salta y el nuevo no: es la diferencia buscada.
- **16 por línea, prueba dirigida:** 16 sprites sólidos en fila; píxeles de sprite en
  la línea: viejo 192 / nuevo 256 (= 16 × 8 × 2), y `OVERFLOW` a los 16.
- **Tabla por línea, prueba dirigida:** barra vertical con X[L] = 3L mod 200 (cada línea
  desplazada 2·X[L] píxeles físicos respecto a la línea 0) y barra horizontal con
  Y[L] = 7L mod 256: 0 errores en las 960 líneas medidas.
- **OAM sombra, camino completo** (`video_bus` + `video_core` cableados como en
  `Board.vhd`, CPU simulado a 3,375 MHz): sprite 0 escrito solo en la sombra; sin commit
  no aparece en 3 frames; commit en la línea 50 del frame 3: ese frame sigue sin él (0
  píxeles en la línea 64) y desde el frame 4 aparece (16 píxeles). Con el `Data_bus_mux`
  real y el dato tomado donde lo toma el 6502: lecturas correctas, `INC` y `DEC DEC`
  (lectura + escritura del viejo + escritura del nuevo en ciclos seguidos), tres
  escrituras seguidas a direcciones distintas, y `$D8FF`/`$D9A0` dejan el bus libre.

**Monitor v3.5.0:** 6 entradas nuevas en la tabla de vídeo (versión 4), en las 11 libres:
`vc_line_scroll_enable` (`$BEDF`), `vc_oam_dma` (`$BEE2`, copia un array a la sombra y
hace el commit), `vc_line_scroll_fill` (`$BEE5`), `vc_line_scroll_set` (`$BEE8`),
`vc_line_scroll_load` (`$BEEB`) y `vc_oam_commit` (`$BEEE`). El bitstream de `impl/` ya
lleva esta ROM.

**Probado en la placa** (2026-12-05): arranque normal del monitor y del APP LAUNCHER, y
`examples/raster` de la librería cc65 (onda y parallax con la tabla por línea, 16 bolas
sin parpadeo y fila de 16 sprites en la misma línea), con `vc_oam_dma` de `vc.lib` y de
la ROM (`vcrom.lib`), y con la sombra usada directamente como tabla de sprites. Programa
mínimo de lectura con el 6502 real: 160 bytes leídos sin error, `INC INC`/`DEC`/`ASL`/
`INC abs,X` correctos y 32.000 escrituras + lecturas sin error.

## 13. IRQ de vídeo, colisión sprite↔sprite y multiplicador/divisor (Fase 23)

- **IRQ de vídeo** (`$D81E`-`$D820`, en `video_bus`, dominio `clk_sys`): dos fuentes
  por nivel desde `video_core`, `vblank_f` (ahora registrado para no dar glitches al
  sincronizarlo) y `line_match` (registrado, alto durante la línea física 2N con N =
  `IRQ_LINE`, sólo con `v_cnt < 480`). Cada una pasa por dos flip-flops y su flanco de
  subida marca un bit pendiente; se borra escribiendo 1 (si coinciden, gana la marca).
  `vid_irq = OR(pend AND en)` entra en `irq_combined` de `Board.vhd`.
- **Colisión sprite↔sprite** (`$D821`-`$D824`, `STATUS` bit 3): el selector de píxel se
  partió en dos procesos; el primero da `lb_hit`, el vector de huecos con un píxel opaco
  en `x0_log`, que comparten la selección y la colisión. El line buffer guarda además el
  índice OAM de cada hueco (`lb_idx`, 5 bits). Por cada píxel visible, `lb_hit`
  registrado da los dos huecos de menor índice (`h2 = h and (h - 1)`) y sus dos bits se
  marcan en `sc_acc`. Al empezar la línea 480 se publica en `sc_out` y `spr_hit_f`, y se
  limpia. `video_bus` copia la máscara en el flanco sincronizado del VBLANK. Comparar
  todos los pares (lo que se descartó antes por coste) no hace falta: sólo hay 16 huecos
  por línea y basta con los dos primeros opacos.
- **Multiplicador/divisor** (`src/math_unit.vhd`, `$C050`-`$C05F`): producto 17 × 17
  con signo en DSP (la extensión de signo sólo con `SIGNED = 1`) y división con resto
  de 4 bits por ciclo de `clk_sys`, que empieza de nuevo con cada escritura en A, B o
  `CTRL` y termina 5 ciclos de `clk_sys` después. Con signo, valores absolutos y signo
  del resultado aplicado a la salida (semántica de C).

| Recurso | §12 (C) | Fase 23 |
|---|---:|---:|
| Logic | 5546 (65 %) | **6054 (71 %)** |
| Register | 2949 (44 %) | **3204 (48 %)** |
| RAM16 | 51 | 55 |
| CLS | 3636 (85 %) | **3804 (89 %)** |
| BSRAM | 24 / 26 | 24 / 26 |
| DSP | 2 | 2,5 |

Sin slack negativo y sin latches. Fmax: `pix` 29,2 MHz (necesita 27), `cpuclk` 25,3 MHz,
`sysclk` 14,5 MHz (6,75).

**Verificación (GHDL):**

- **Multiplicador/divisor:** 3030 casos (límites y aleatorios, con y sin signo) contra un
  modelo, con el bus del 6502 simulado (escrituras `STA` y lecturas `LDA abs` seguidas):
  0 errores.
- **IRQ y colisión** (`video_bus` + `video_core` + `Data_bus_mux` cableados como en la
  placa): máscara `23 02 70 00` para una escena con cuatro grupos de sprites solapados,
  separados se limpia, `SPR_HIT` acompaña a la máscara; IRQ de línea 100 en `v_cnt` 200,
  de VBLANK en 480 y de línea 0 en 0; la línea 240 no dispara; los pendientes se marcan
  con la fuente apagada. 25 comprobaciones sin error.
- **Compatibilidad** contra el core anterior, 3 semillas: 0 diferencias de imagen
  (`STATUS` comparado sin el bit 3 nuevo y con el bit 7 un ciclo más tarde).

**Monitor v3.6.0:** la IRQ salta por `JMP ($077E)`, vector en RAM que apunta a un `RTI`
por defecto. Al arrancar y al volver de un programa, `irq_reset` hace `SEI`, restaura el
vector, apaga las IRQ de vídeo (`$D81E` = 0) y borra los pendientes. La zona de RAM del
monitor baja a `$0200-$077D`.

**Probado en la placa** (2026-12-05) con un programa en C enlazado con `vc.lib`, con el
mismo resultado que en el emulador: 12.000 operaciones de `hw_mul16`/`hw_div16`/… sin
error, `vc_spr_hit` de los sprites 0-9 correcto, `vc_wait_frame` cuenta 120 frames en
120 IRQ de VBLANK y 121 IRQ de línea, y un bucle de ~25 ms da 2 frames. 500
multiplicaciones + divisiones: 29 frames con las rutinas de cc65, 8 con el hardware
(incluye el bucle y el generador aleatorio). Al salir, el monitor sigue respondiendo.

## 14. Fundido a negro o a blanco (Fase 24)

`$D825` (en `video_bus`): nivel de 4 bits y bit de "a blanco". En `video_core`:

- **Tabla de 16 entradas** (`ftab`, componente → componente). Cuando el registro
  sincronizado cambia, se recalcula en 16 ciclos de `clk_pixel`, **sólo en las líneas
  480-523**: el frame visible nunca mezcla niveles. Sin multiplicador: `facc` acumula
  `c·k` sumando `k = 15 - N`, y `(c·k·17 + 136) >> 8` da `round(c·k/15)` exacto para
  c, k en 0..15 (comprobado en los 256 casos). A blanco se rellena la tabla al revés:
  `ftab(15-c) = 15 - y(c)`.
- **Salida:** `rgb12` → registro → tabla (R, G, B) → registro → TMDS. `hs/vs/de` y los
  contadores que van a `hdmi_tx` se retrasan los mismos 2 ciclos. Antes, el mux de color
  iba sin registro hasta el codificador TMDS.

**Camino crítico.** La primera compilación dejó `pix` en 27,17 MHz (necesita 27). El
peor camino no era el fundido sino el selector de sprites: `h_cnt` → `x0_log` (resta y
comparaciones) → `lb_hit` → `lb_pick_*`. Con el chip al 89 % de CLS, el place & route lo
ubicó peor que en la Fase 23 (29,2 MHz). Arreglo: `x0_spr`, el mismo valor que `x0_log`
pero calculado en un registro con el `h_cnt` del ciclo siguiente (mismo reset y misma
vuelta), y `lb_hit` usa `x0_spr`. Resultado: **`pix` 36,45 MHz** con 18 niveles.

| Recurso | Fase 23 | Fase 24 |
|---|---:|---:|
| Logic | 6054 (71 %) | **6141 (72 %)** |
| Register | 3204 (48 %) | **3316 (49 %)** |
| CLS | 3804 (89 %) | **3815 (89 %)** |
| BSRAM | 24 / 26 | 24 / 26 |
| DSP | 2,5 | 2,5 |

Sin slack negativo. Fmax: `pix` 36,45 MHz (27), `cpuclk` 26,8 MHz (3,375), `sysclk`
18,0 MHz (6,75).

**Verificación (GHDL)**, core de HEAD (Fase 23) contra el nuevo con los mismos estímulos
aleatorios (VRAM, OAM, paletas, scroll, bandas, setup; 32 sprites):

- **`FADE` = 0**, 2 semillas de 1 millón de ciclos: la salida TMDS nueva es la vieja
  retrasada 2 ciclos, sin ninguna diferencia en imagen, sincronías, `STATUS` ni
  `audio_req`. Las únicas diferencias (≈ 510 ciclos por semilla) están en la isla de
  datos: las muestras de audio se toman con un contador libre y los paquetes se deciden
  con `h_cnt`, que ahora llega 2 ciclos más tarde, así que una muestra que cae en esa
  ventana sale en la isla de la línea siguiente (32 µs, inaudible).
- **`FADE` al azar** (a negro y a blanco, cambiado en mitad del frame), 2 semillas de 3
  millones de ciclos: 4,35 millones de píxeles fundidos, todos iguales a la fórmula
  aplicada al píxel viejo, con el nivel tomado en el VBLANK anterior.

**Monitor v3.6.1:** `irq_reset` (arranque y vuelta de un programa) escribe también
`$D825 = 0`, para que un juego que termina en negro no deje la pantalla apagada.

**Probado en la placa** (2026-12-05): `examples/fade` de la librería (fundido a negro y a
blanco con 16 bolas moviéndose sin parar, 60 frames por segundo) se ve bien, y
`examples/irqmath` da lo mismo que en la Fase 23.

## 15. Bancos de PSRAM: 4 MB (Fase 25)

La PSRAM de la Tang Nano 9K tiene dos chips de 4 MB y la RAM del CPU (`$0800-$7FFF`) solo
usaba 32 KB del primero. `src/psram/bank_unit.vhd` calcula la dirección física de 22 bits
de cada ciclo:

- `$0800-$7FFF` → la misma (los bancos 0-7 siguen siendo la RAM normal).
- `$E000-$EFFF` → `BK_WIN * 4096 + (dir AND $FFF)`: ventana de 4 KB, siempre activa.
- `$C066/$C067` → `PS_PTR`; `$C066` le suma 1 al terminar el ciclo.

**Por qué en `$E000`.** La primera idea era `$6000-$7FFF` con un bit para encenderla, pero
ahí está la pila de cc65 (`$7E00-$7FFF`): con la ventana encendida cualquier función de C
con parámetros se rompería. `$E000-$EFFF` no la decodificaba nadie (`Data_bus_mux` deja
el bus en Z), así que la ventana puede estar siempre activa y no le quita RAM a nadie.
`$F000-$FFFF` no sirve: los vectores `$FFFA-$FFFF` se leen de la ROM.

**Temporización.** Los registros van en el flanco de subida de `cpu_clk`, el mismo que
cambia la dirección del CPU: el puntero ya vale +1 en el ciclo siguiente. `psram_ram`
ahora recibe 22 bits en lugar de 15 y toma el byte de la lectura del bit 0 registrado de
la petición. La captura en el dominio de 81 MHz sigue 3 ciclos después del flanco
(≥ 25 ns), aunque la dirección pase ahora por un multiplexor más (unos pocos ns).

**Lo que no funcionó:** para dar margen al multiplexor probé capturar un ciclo más tarde
(4 en vez de 3). En la placa el CPU no llegó ni a imprimir el monitor: con ese ciclo de
más la lectura ya no termina antes del flanco del CPU. El margen de lectura de la PSRAM
es menor de lo que sugería el comentario de `psram_ram` (que ahora lo advierte). Ese cruce
de dominios es asíncrono en el SDC: el tiempo estático no lo ve, solo la placa.

| Recurso | Fase 24 | Fase 25 |
|---|---:|---:|
| Logic | 6141 (72 %) | **6341 (74 %)** |
| Register | 3316 (49 %) | **3359 (50 %)** |
| CLS | 3815 (89 %) | **3842 (89 %)** |
| BSRAM | 24 / 26 | 24 / 26 |

Sin slack negativo. Fmax: `pix` 35,75 MHz (27), `cpuclk` 26,97 MHz (3,375), `mem`
101,1 MHz (81).

**Verificación:**

- GHDL (`sim/bank/tb_bank.vhd`): direcciones físicas de la RAM, la ventana (reset en el
  banco 8, banco 1000, bordes `$DFFF`/`$F000`/vectores), lectura de los registros,
  `PEEK` sin avance, `DATA` con avance y vuelta de `$3FFFFF` a 0, reset. 0 errores.
- Emulador (`test_perif`, `test_fase25`) con el mismo comportamiento.
- `examples/psram` de la librería en el emulador: firma en los 1016 bancos libres
  (puerto → ventana y ventana → puerto), 256 KB de datos escritos a 207 KB/s y releídos,
  bancos 0-7 = RAM normal, y una película de 128 fotogramas (150 KB) reproducida desde la
  PSRAM a 60 fps sin perder frames.

**Probado en la placa** (2026-12-06, bitstream cargado en SRAM con `programmer_cli`):
`examples/psram` da exactamente lo mismo que en el emulador: registros, 1016 bancos y
256 KB sin errores, 207 KB/s escribiendo, y la película a 60 fps con 0 frames perdidos.
