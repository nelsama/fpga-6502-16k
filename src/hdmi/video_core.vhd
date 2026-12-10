-- ============================================================================
-- video_core.vhd  --  Motor de video por TILES desde BSRAM (Fase 3 validada)
--
-- MODELO: coprocesador grafico tipo VIC-II/NES. NO hay framebuffer de pixeles:
-- el motor lee el tilemap y los patrones desde la BSRAM y genera los pixeles al
-- vuelo.
--
-- GEOMETRIA (congelada):
--   Timing de barrido : 858 x 525 @ 27 MHz  ->  720x480 @ 60 Hz
--   Zona util         : 640 x 480, centrada (40 px de margen por lado)
--   Margen            : color de fondo (BG_COLOR)
--   Resolucion logica : 320 x 240      (escalado x2)
--   Celdas            : 40 x 30 tiles de 8x8
--
-- PIPELINE DE FETCH (2 etapas, latencia fija, sin maquina de estados):
--
--   ciclo n-2 : cell_addr = celda de x0(n-2)   -> tilemap + attr   (BSRAM A)
--   ciclo n-1 : tile_dout = tile[celda]        -> pat_addr          (BSRAM B)
--   ciclo n   : pat_dout  = patron de ese tile -> pixel             (salida)
--
--   Para alinear la salida se retrasan 2 ciclos: el indice de bit (bitidx2),
--   el margen (margen2) y las sincronias (hs2/vs2/de2). El color de la celda
--   (attr_d1) se retrasa 1 ciclo porque la BSRAM ya entrega su salida
--   registrada. El resultado es un desplazamiento horizontal de 1 pixel
--   logico, absorbido por los 40 px de margen. No hay desplazamiento vertical.
--
--   Esta es la tecnica que RESOLVIO el bloqueo de las fases anteriores:
--   SIEMPRE se presenta una direccion por ciclo (direccion calculada de la
--   posicion actual) y se retrasa la salida, en lugar de encadenar maquinas
--   de estado con esperas. Es imposible desalinear el pipeline.
--
-- Los 4 patrones de la Fase 2 (damero, marco, diagonal, solido) se cargan
-- en la BSRAM y se dibujan como tiles reales sobre un tilemap 40x30.
--
-- FASE 4 (proxima): esta version NO tiene aun el bus del CPU. Solo es la
-- referencia visual validada en hardware. La ruta CPU->VRAM se anade encima,
-- multiplexando el puerto A de la VRAM (inicializacion vs. CPU), todo en el
-- mismo dominio clk_pixel para no violar la regla de reloj unico de BSRAM.
-- ============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_core is
    generic (
        HDMI_FULL : boolean := true       -- false = DVI (solo imagen)
    );
    port (
        clk_27      : in  std_logic;
        clk_pixel_o : out std_logic;      -- 27 MHz de pixel (del PLL de HDMI)
        audio_req   : out std_logic;      -- cambia en cada muestra (48 kHz)
        audio_in    : in  std_logic_vector(15 downto 0) := (others => '0');
        rst_n       : in  std_logic;

        -- Escritura desde el CPU (ya sincronizada por video_bus: pulso de
        -- 1 ciclo de clk_vid, con area/dir/dato estables).
        vid_we      : in  std_logic;
        vid_area    : in  std_logic_vector(1 downto 0);
        vid_addr    : in  std_logic_vector(10 downto 0);
        vid_data    : in  std_logic_vector(7 downto 0);
        vid_hi      : in  std_logic;
        vid_spr     : in  std_logic;   -- area 11: 1 = patron sprite, 0 = OAM
        vid_bank    : in  std_logic := '0';  -- area 10: banco de patrones de fondo (0/1)
        -- LECTURA DE LA VRAM POR EL CPU (Fase 27): vid_rd es un pulso por cada
        -- operacion del puerto (a la vez que vid_we si tambien escribe). Tras
        -- la escritura se lee vid_raddr por el puerto A y la palabra sale por
        -- vid_rword (bytes en 7:0; patrones: plano1 & plano0; OAM: 0) cuando
        -- cambia vid_rdone. Durante init/SETUP no se lee.
        vid_rd      : in  std_logic := '0';
        vid_raddr   : in  std_logic_vector(10 downto 0) := (others => '0');
        vid_rword   : out std_logic_vector(15 downto 0);
        vid_rdone   : out std_logic;

        -- Registros de SCROLL (escritos por el CPU, dominio de video)
        sc_x_in     : in  std_logic_vector(10 downto 0);  -- offset X (0..2047)
        sc_y_in     : in  std_logic_vector(10 downto 0);  -- offset Y (0..2047)
        sc_we       : in  std_logic;                      -- pulso: cargar scroll
        sc_stride   : in  std_logic_vector(7 downto 0);   -- ancho del mapa

        -- Split de raster (Fase 8), hasta 3 bandas:
        --   raster_line0 : fin de la banda SUPERIOR (banda 2). $FF = sin banda top.
        --   band2_x/y   : scroll de la banda SUPERIOR.
        --   raster_line1 : fin de la banda MEDIA. $FF = sin banda bottom.
        --   band3_x/y   : scroll de la banda INFERIOR.
        --   La banda MEDIA usa el scroll NORMAL (sc_x_in/sc_y_in).
        raster_line0 : in  std_logic_vector(7 downto 0);
        band2_x     : in  std_logic_vector(10 downto 0);
        band2_y     : in  std_logic_vector(10 downto 0);
        raster_line1 : in  std_logic_vector(7 downto 0);
        band3_x     : in  std_logic_vector(10 downto 0);
        band3_y     : in  std_logic_vector(10 downto 0);

        -- Status del video (registro de LECTURA $D803)
        --   bit 7 = VBLANK, bit 6 = SPRITE_OVERFLOW, bit 5 = SOLID_HIT,
        --   bit 4 = VIDEO_READY (1 = inicializacion de VRAM terminada),
        --   bit 3 = SPR_HIT (colision sprite<->sprite, Fase 23)
        status_out  : out std_logic_vector(7 downto 0);
        clear_stats : in  std_logic;   -- SIN USO: no hay flags sticky (ver STATUS)

        -- SETUP de video por hardware (Fase 15, registro $D816)
        --   setup_req : pulso de 1 ciclo de clk_pixel. Reinicia la secuencia de
        --               inicializacion: limpia tilemap, atributos, patrones,
        --               sprites y re-expande la fuente. Mientras corre,
        --               setup_busy='1' y las escrituras del CPU a la VRAM se
        --               ignoran (no pueden corromper el setup).
        --   setup_busy: 1 mientras el setup esta en curso (= not init_done).
        setup_req   : in  std_logic;
        setup_busy  : out std_logic;

        -- PALETA ESCRIBIBLE (dominio de video). Puerto indirecto con auto-incremento:
        --   pal_wr  : pulso de 1 ciclo de clk_pixel: escribir una entrada
        --   pal_ptr : indice de entrada (6 bits):
        --              0-15 fondo 0-3, 16-31 sprite 0-3,
        --             32-47 fondo 4-7, 48-63 sprite 4-7
        --             (bit 4 = banco, bit 5 = paletas altas)
        --   pal_lo  : color[7:0]
        --   pal_hi  : color[11:8] (bits 3:0)
        -- Al escribir (pal_wr=1) se carga la entrada pal_ptr y el puntero avanza
        -- (gestionado en video_bus).
        pal_wr      : in  std_logic;
        pal_ptr     : in  std_logic_vector(5 downto 0);
        pal_lo      : in  std_logic_vector(7 downto 0);
        pal_hi      : in  std_logic_vector(3 downto 0);

        -- COLOR DE LA FUENTE (registro $D818, en video_bus).
        --   Elige la entrada de paleta que usa el trazo de la fuente al
        --   expandirse en la fase 4 (MASK_LO/MASK_HI):
        --     0 = color 0 (invisible), 1 = color 1, 2 = color 2, 3 = color 3.
        --   Se aplica al re-expandir la fuente (SETUP, $D816).
        font_color_in : in std_logic_vector(1 downto 0);

        -- TABLA DE SCROLL POR LINEA (Fase 21, registros $D819-$D81C en video_bus)
        --   ls_ctrl_in : bit0 = tabla X activa, bit1 = tabla Y activa (estable).
        --   ls_wr      : pulso de 1 ciclo de clk_pixel: escribir una entrada.
        --   ls_addr    : tabla (bit 8: 0 = X, 1 = Y) & linea logica (7:0).
        --   ls_data    : valor de scroll (11 bits).
        --   Con la tabla activa, cada linea logica L usa scroll = tabla[L] en ese
        --   eje (en vez del scroll de su banda). Por defecto apagada.
        ls_ctrl_in  : in std_logic_vector(1 downto 0) := "00";
        ls_wr       : in std_logic := '0';
        ls_addr     : in std_logic_vector(8 downto 0) := (others => '0');
        ls_data     : in std_logic_vector(10 downto 0) := (others => '0');
        --   ls_cnt     : cuantas lineas seguidas reciben el valor (Fase 28,
        --                LS_COUNT; 0 = 256). Se copian a 1 linea por ciclo, sin
        --                pasar de la 255, con una cola de 4 peticiones.
        ls_cnt      : in std_logic_vector(7 downto 0) := x"01";

        -- OAM SOMBRA (Fase 22, $D900-$D9EF y $D81D en video_bus)
        --   oam_commit : pulso: copiar la sombra a la OAM en el siguiente VBLANK.
        --   oam_ext    : 1 = el CPU escribio en la sombra de los sprites 32-47
        --                ($D9A0-$D9EF) desde el ultimo reset o SETUP: la copia
        --                lleva 240 bytes. Con 0 lleva 160, como en el core de
        --                32 sprites (Fase 26). Nivel casi estatico de clk_sys.
        --   sh_raddr   : direccion de lectura de la sombra (0..239).
        --   sh_rdata   : dato de la sombra (1 ciclo de latencia).
        oam_commit  : in  std_logic := '0';
        oam_ext     : in  std_logic := '0';
        sh_raddr    : out std_logic_vector(7 downto 0);
        sh_rdata    : in  std_logic_vector(7 downto 0) := (others => '0');

        -- IRQ DE VIDEO (Fase 23, registros en video_bus)
        --   irq_line   : linea logica (0..239) de la IRQ de linea. Valor estable.
        --   line_match : nivel: 1 durante la primera linea fisica de la linea
        --                logica irq_line (32 us). video_bus detecta el flanco.
        irq_line    : in  std_logic_vector(7 downto 0) := x"FF";
        line_match  : out std_logic;
        -- COLISION SPRITE <-> SPRITE (Fase 23)
        --   spr_coll : bit i = el sprite i (0..47) toco a otro sprite (pixeles
        --              opacos en el mismo punto) en el frame anterior. Se
        --              actualiza al empezar el VBLANK y queda estable todo el frame.
        spr_coll    : out std_logic_vector(47 downto 0);
        -- FUNDIDO (Fase 24, registro $D825 en video_bus). Valor estable.
        --   fade(3:0) = nivel N (0 = imagen normal, 15 = todo negro o blanco)
        --   fade(4)   = 0 fundido a negro, 1 fundido a blanco
        --   Cada componente c (0-15) de la imagen final sale como
        --   round(c*(15-N)/15) (a negro) o 15 - round((15-c)*(15-N)/15) (a
        --   blanco). Un cambio se aplica en el siguiente VBLANK.
        fade_in     : in  std_logic_vector(4 downto 0) := "00000";

        tmds_c0_p   : out std_logic;
        tmds_c0_n   : out std_logic;
        tmds_c1_p   : out std_logic;
        tmds_c1_n   : out std_logic;
        tmds_c2_p   : out std_logic;
        tmds_c2_n   : out std_logic;
        tmds_ck_p   : out std_logic;
        tmds_ck_n   : out std_logic
    );
end entity;

architecture rtl of video_core is

    signal clk_pixel  : std_logic;
    signal tq0, tq1, tq2 : std_logic_vector(9 downto 0);

    -- ========================================================================
    -- TIMING DE BARRIDO - CONGELADO (858 x 525)
    -- ========================================================================
    constant H_VISIBLE  : integer := 720;
    constant H_SYNC_ON  : integer := 736;
    constant H_SYNC_OFF : integer := 797;   -- 62 pixeles
    constant H_TOTAL    : integer := 858;

    constant V_VISIBLE  : integer := 480;
    constant V_SYNC_ON  : integer := 489;
    constant V_SYNC_OFF : integer := 494;   -- 6 lineas
    constant V_TOTAL    : integer := 525;

    -- BG_COLOR (Fase 14): color del margen y del fondo "vacio".
    --   NO tiene registro propio: se toma de la ENTRADA 15 de la paleta de
    --   FONDO (pal_bg(15)). Asi el CPU lo cambia escribiendo esa entrada con
    --   el puerto de paleta ($D813=15, $D814, $D815) y no gasta FFs extra.
    --   Valor por defecto = pal_bg(15) inicial (ver pal_bg) = azul cielo.
    --   (Ya no hay senal bg_rgb24: el mux final trabaja en 12 bits y se
    --   expande a 24 una sola vez al final, ver COLOR FINAL.)

    signal h_cnt : unsigned(9 downto 0) := (others => '0');
    signal v_cnt : unsigned(9 downto 0) := (others => '0');

    -- ========================================================================
    -- SCROLL (Fase 6)
    --   scroll_x / scroll_y : desplazamiento de la camara (en pixeles).
    --   map_stride          : ancho del mapa en celdas (paso de fila).
    --   El CPU los escribe via video_bus ($D804/$D805/$D806).
    -- ========================================================================
    signal scroll_x   : unsigned(10 downto 0) := (others => '0');
    signal scroll_y   : unsigned(10 downto 0) := (others => '0');
    signal map_stride : unsigned(7 downto 0) := to_unsigned(64, 8);

    -- sincronizacion de los registros de scroll (clk_sys -> clk_pixel)
    signal scx_s1, scx_s2 : std_logic_vector(10 downto 0) := (others => '0');
    signal scy_s1, scy_s2 : std_logic_vector(10 downto 0) := (others => '0');
    signal scs_s1, scs_s2 : std_logic_vector(7 downto 0) := x"40";

    -- split de raster (sincronizado)
    signal rl0_s1, rl0_s2 : std_logic_vector(7 downto 0) := x"FF";
    signal b2x_s1, b2x_s2 : std_logic_vector(10 downto 0) := (others => '0');
    signal b2y_s1, b2y_s2 : std_logic_vector(10 downto 0) := (others => '0');
    signal rl1_s1, rl1_s2 : std_logic_vector(7 downto 0) := x"FF";
    signal b3x_s1, b3x_s2 : std_logic_vector(10 downto 0) := (others => '0');
    signal b3y_s1, b3y_s2 : std_logic_vector(10 downto 0) := (others => '0');

    -- banda activa (0 = superior usa band2,
    --                1 = media usa scroll normal,
    --                2 = inferior usa band3)
    signal band_idx       : unsigned(1 downto 0) := "00";

    signal hs : std_logic := '1';
    signal vs : std_logic := '1';
    signal de : std_logic := '0';
    signal margen : std_logic := '0';

    -- ========================================================================
    -- POSICION LOGICA (combinacional, calculada de h_cnt/v_cnt)
    -- ========================================================================
    signal x0_log : unsigned(8 downto 0) := (others => '0');
    -- x0_spr: el mismo valor que x0_log, pero REGISTRADO (se calcula con el
    -- h_cnt del ciclo siguiente). Lo usa el selector de sprites (lb_hit), que
    -- era el camino critico del reloj de pixel (Fase 24).
    signal x0_spr : unsigned(8 downto 0) := (others => '0');
    signal y0_log : unsigned(8 downto 0) := (others => '0');
    signal x0_world : unsigned(10 downto 0) := (others => '0');
    signal y0_world : unsigned(10 downto 0) := (others => '0');

    -- ========================================================================
    -- DIRECCIONAMIENTO DE CELDA
    -- ========================================================================
    signal x_cell    : unsigned(7 downto 0) := (others => '0');
    signal y_cell    : unsigned(7 downto 0) := (others => '0');
    signal cell_addr : unsigned(10 downto 0) := (others => '0');

    -- ========================================================================
    -- SALIDAS DE LA VRAM (puerto B, 1 ciclo de latencia)
    -- ========================================================================
    signal tile_dout : std_logic_vector(7 downto 0)  := (others => '0');
    signal attr_dout : std_logic_vector(7 downto 0)  := (others => '0');
    signal pat_dout  : std_logic_vector(15 downto 0) := (others => '0');

    -- salida del banco de fuente (1bpp). Lo usa la fase de init para
    -- expandir la fuente a pat_arr. El CPU no lo lee.
    signal font_dout      : std_logic_vector(8 downto 0) := (others => '0');

    -- ========================================================================
    -- PIPELINE - ETAPA 1
    -- ========================================================================
    signal row_t1   : unsigned(2 downto 0) := (others => '0');
    signal bitidx1  : unsigned(2 downto 0) := (others => '0');
    -- atributo de la celda, alineado con pat_dout (etapa 2). Se usan:
    --   bit 7 PRIO (la celda tapa sprites), bit 5 FLIP_X, bits 2:0 paleta.
    --   (bit 6 FLIP_Y se usa un ciclo antes, directamente de attr_dout.)
    signal attr_d1  : std_logic_vector(7 downto 0) := (others => '0');
    signal margen1  : std_logic := '0';
    signal hs1, vs1, de1 : std_logic := '1';

    signal pat_addr : unsigned(11 downto 0) := (others => '0');  -- banco & tile*8+fila

    -- ========================================================================
    -- PIPELINE - ETAPA 2
    -- ========================================================================
    signal bitidx2  : unsigned(2 downto 0) := (others => '0');
    signal margen2  : std_logic := '0';
    signal hs2, vs2, de2 : std_logic := '1';

    -- ========================================================================
    -- COLOR
    -- ========================================================================
    signal pixcode : std_logic_vector(1 downto 0) := (others => '0');
    signal bitidx_f : unsigned(2 downto 0) := (others => '0');  -- bitidx2 con FLIP_X
    signal row_f    : unsigned(2 downto 0) := (others => '0');  -- row_t1 con FLIP_Y
    signal pal_idx : std_logic_vector(4 downto 0) := (others => '0');
    signal pal_rgb : std_logic_vector(11 downto 0) := (others => '0');
    signal rgb12   : std_logic_vector(11 downto 0) := (others => '0');
    signal rgb24   : std_logic_vector(23 downto 0) := (others => '0');

    type pal_t is array (0 to 31) of std_logic_vector(11 downto 0);
    -- PALETAS ESCRIBIBLES POR EL CPU (Fase 13; 8+8 paletas desde la Fase 20).
    --   Señales inicializadas a los valores por defecto y escribibles via el
    --   puerto indirecto $D813-$D815.
    --   Indice dentro del banco = paleta[4:2] + color[1:0]  (0..31).
    --   Las paletas 4-7 arrancan como COPIA de las 0-3: un programa antiguo que
    --   tuviera basura en el bit alto de paleta (bit 2 del atributo, bit 3 de
    --   FLAGS) se ve igual mientras no las redefina.
    --   Mapa de PAL_PTR (6 bits) -> banco/indice:
    --     ptr(4) = banco (0 fondo, 1 sprite); indice = ptr(5) & ptr(3:0).
    --     0-15 fondo 0-3 | 16-31 sprite 0-3 | 32-47 fondo 4-7 | 48-63 sprite 4-7
    --   Viven en RAM DISTRIBUIDA (RAM16): escritura sincrona, lectura asincrona
    --   (misma latencia que con registros). Antes eran 32x12 FF y muxes 16:1.
    --   Cada banco tiene UN solo puerto de lectura; por eso BG_COLOR (entrada 15
    --   del fondo, que se lee aparte para el margen) tiene su propia copia en un
    --   registro (bg_color), que se actualiza a la vez que pal_bg(15).
    signal pal_bg : pal_t := (
        x"000", x"00A", x"0CF", x"FFF",   -- paleta 0 - TEXTO / cielo (azul / cian / blanco)
        x"000", x"A62", x"AAA", x"FFF",   -- paleta 1 - TERRENO (tierra marron / piedra gris / blanco)
        x"000", x"0A0", x"060", x"0F0",   -- paleta 2 - VEGETACION (verde / verde oscuro / verde)
        x"000", x"888", x"840", x"48C",   -- paleta 3 - TEXTO VERDE; entrada 15 = BG_COLOR (azul cielo)
        -- paletas 4-7: copia de 0-3 (la entrada 31 NO es BG_COLOR)
        x"000", x"00A", x"0CF", x"FFF",
        x"000", x"A62", x"AAA", x"FFF",
        x"000", x"0A0", x"060", x"0F0",
        x"000", x"888", x"840", x"48C"
    );
    signal pal_spr : pal_t := (
        x"000", x"F80", x"840", x"000",   -- paleta 0 - piel / marron / negro
        x"000", x"00F", x"0FF", x"FFF",   -- paleta 1 - azul / cian / blanco
        x"000", x"F0F", x"F00", x"FFF",   -- paleta 2 - magenta / rojo / blanco
        x"000", x"0F0", x"F80", x"FFF",   -- paleta 3 - verde / naranja / blanco
        -- paletas 4-7: copia de 0-3
        x"000", x"F80", x"840", x"000",
        x"000", x"00F", x"0FF", x"FFF",
        x"000", x"F0F", x"F00", x"FFF",
        x"000", x"0F0", x"F80", x"FFF"
    );
    attribute syn_ramstyle : string;
    attribute syn_ramstyle of pal_bg  : signal is "distributed_ram";
    attribute syn_ramstyle of pal_spr : signal is "distributed_ram";
    -- copia de pal_bg(15) = BG_COLOR (margen y fondo vacio)
    signal bg_color : std_logic_vector(11 downto 0) := x"48C";

    -- ========================================================================
    -- TABLA DE SCROLL POR LINEA (Fase 21): 2 x 256 entradas de 11 bits (X e Y)
    --   en un bloque BSRAM. Escritura por ls_wr; lectura registrada (1 ciclo).
    --   Al final de cada linea fisica se leen X (h = H_TOTAL-4) e Y (H_TOTAL-3)
    --   de la linea logica SIGUIENTE y en h = H_TOTAL-1 se cargan en el scroll,
    --   el mismo instante en que hoy cambian las bandas.
    -- ========================================================================
    type lstab_t is array (0 to 511) of std_logic_vector(10 downto 0);
    signal lstab    : lstab_t;
    attribute syn_ramstyle of lstab : signal is "block_ram";
    signal ls_raddr : unsigned(8 downto 0) := (others => '0');
    signal ls_q     : std_logic_vector(10 downto 0) := (others => '0');
    signal ls_nl    : unsigned(7 downto 0) := (others => '0');   -- linea logica siguiente
    -- REPETICION (Fase 28): cola de peticiones (direccion, valor, lineas) y
    -- motor que escribe una linea por ciclo de clk_pixel (256 lineas = 9,5 us).
    -- Una peticion de menos de ~95 lineas termina antes de que el CPU pueda
    -- escribir la siguiente; con 4 en cola no se pierde ninguna en la practica
    -- (la tabla tiene 256 lineas por eje).
    type lsq_addr_t is array (0 to 3) of unsigned(8 downto 0);
    type lsq_data_t is array (0 to 3) of std_logic_vector(10 downto 0);
    type lsq_cnt_t  is array (0 to 3) of unsigned(8 downto 0);
    signal lsq_addr : lsq_addr_t := (others => (others => '0'));
    signal lsq_data : lsq_data_t := (others => (others => '0'));
    signal lsq_cnt  : lsq_cnt_t  := (others => (others => '0'));
    signal lsq_n    : integer range 0 to 4 := 0;
    signal lsr_busy : std_logic := '0';
    signal lsr_addr : unsigned(8 downto 0) := (others => '0');
    signal lsr_data : std_logic_vector(10 downto 0) := (others => '0');
    signal lsr_rem  : unsigned(8 downto 0) := (others => '0');
    signal lsc_s1, lsc_s2 : std_logic_vector(1 downto 0) := "00";
    signal lsx_next, lsy_next : std_logic_vector(10 downto 0) := (others => '0');

    -- ========================================================================
    -- INICIALIZACION DE LA VRAM
    -- ========================================================================
    signal init_phase : integer range 0 to 4 := 0;
    signal init_cnt   : integer range 0 to 2047 := 0;
    signal col_cnt    : integer range 0 to 63 := 0;
    signal init_done  : std_logic := '0';

    -- SETUP por hardware (Fase 15): el CPU pide un reinicio de la secuencia de
    -- inicializacion. setup_req es un PULSO de 1 ciclo de clk_pixel ya
    -- sincronizado por video_bus (no hace falta re-sincronizar aqui).
    -- 1 = la secuencia en curso es un SETUP (limpiar), no la init de arranque.
    -- Fuerza datos limpios (tilemap/atributos/patrones a 0) y re-expande fuente.
    signal setup_latch : std_logic := '0';

    -- fase 4: expansion de la fuente (font_arr 1bpp -> pat_arr 2bpp)
    signal font_init_addr : unsigned(9 downto 0) := (others => '0');
    -- relleno de BIT 0 (plano0) y BIT 1 (plano1): por color 1..3
    type mask4_t is array (0 to 3) of std_logic_vector(7 downto 0);
    constant MASK_LO : mask4_t := (x"00", x"FF", x"00", x"FF");
    constant MASK_HI : mask4_t := (x"00", x"00", x"FF", x"FF");
    -- color de la fuente expandida (viene del registro $D818) y retardo de
    -- direccion (latencia BSRAM)
    signal font_row_d : std_logic_vector(7 downto 0) := (others => '0');
    signal font_pa_d  : std_logic := '0';
    signal font_cnt_d : unsigned(10 downto 0) := (others => '0');
    signal font_cnt_d2 : unsigned(10 downto 0) := (others => '0');

    signal wr_tile : std_logic := '0';
    signal wr_attr : std_logic := '0';
    signal wr_pat  : std_logic := '0';
    signal wr_spr  : std_logic := '0';
    signal wr_addr : std_logic_vector(11 downto 0) := (others => '0');  -- bit 11 = banco de patrones de fondo
    signal wr_data : std_logic_vector(15 downto 0) := (others => '0');

    -- ========================================================================
    -- ESCRITURA DEL CPU (Fase 4, Opcion B)
    --   El CPU escribe 1 byte a la vez. Para los patrones (palabras de 16 bits:
    --   plano 0 en el byte bajo, plano 1 en el byte alto), se retiene el byte
    --   bajo en 'pat_lo' y, al llegar vid_hi=1, se escribe la palabra entera.
    --   Para tilemap/atributos (areas 00/01), el byte se escribe directo en el
    --   byte bajo de la palabra.
    -- ========================================================================
    signal cpu_we_tile : std_logic := '0';
    signal cpu_we_attr : std_logic := '0';
    signal cpu_we_pat  : std_logic := '0';
    signal cpu_we_spr  : std_logic := '0';
    signal cpu_wr_addr : std_logic_vector(11 downto 0) := (others => '0');
    signal cpu_wr_data : std_logic_vector(15 downto 0) := (others => '0');
    -- lectura del CPU por el puerto A (Fase 27)
    signal rd_st       : integer range 0 to 3 := 0;
    signal rword_r     : std_logic_vector(15 downto 0) := (others => '0');
    signal rdone_r     : std_logic := '0';
    signal tile_qa, attr_qa : std_logic_vector(7 downto 0);
    signal pat_qa, spr_qa   : std_logic_vector(15 downto 0);
    signal pat_lo      : std_logic_vector(7 downto 0) := (others => '0');
    signal spr_lo      : std_logic_vector(7 downto 0) := (others => '0');

    -- ========================================================================
    -- OAM EN RAM DISTRIBUIDA (RAM16) -- no consume BSRAM
    --   48 sprites de 8x8 (Fase 26; antes 32). Cada sprite ocupa 5 bytes:
    --     +0 X (0..255), +1 Y (0..255), +2 TILE, +3 FLAGS, +4 COLL_POINT
    --   FLAGS: bit7 FLIP_Y, bit6 FLIP_X, bit5 PRIO, bit4 SCALE2X, bits3:0 PALETA.
    --   COLL_POINT: punto de colision sprite<->tile. byte = dy(7:4) & dx(3:0)?
    --               Se usa offset libre: bits 2:0 = dx (0..7), bits 5:3 = dy (0..7).
    --   Un banco de 48 entradas por campo, con una copia por puerto de lectura.
    --   OJO: como array lineal de 160 bytes Gowin lo duplicaba en FF y RAM16.
    --   Los sprites 32-47 (direcciones 160-239) son nuevos: el reset y el
    --   SETUP los ocultan (Y = $FF), asi un programa de 32 sprites no los ve.
    -- ========================================================================
    constant NSPR : integer := 48;
    type oam8_t is array (0 to NSPR-1) of std_logic_vector(7 downto 0);
    type oam7_t is array (0 to NSPR-1) of std_logic_vector(6 downto 0);
    type oam6_t is array (0 to NSPR-1) of std_logic_vector(5 downto 0);
    type oam2_t is array (0 to NSPR-1) of std_logic_vector(1 downto 0);
    -- (attribute syn_ramstyle declarado junto a las paletas)
    -- copia A: puerto de lectura del evaluador de sprites (indice oam_scan)
    signal oa_x : oam8_t := (others => (others => '0'));
    attribute syn_ramstyle of oa_x : signal is "distributed_ram";
    signal oa_y : oam8_t := (others => (others => '0'));
    attribute syn_ramstyle of oa_y : signal is "distributed_ram";
    signal oa_t : oam8_t := (others => (others => '0'));   -- TILE 0..255
    attribute syn_ramstyle of oa_t : signal is "distributed_ram";
    signal oa_f : oam8_t := (others => (others => '0'));
    attribute syn_ramstyle of oa_f : signal is "distributed_ram";
    -- copia B: puerto de lectura de la colision (indice coll_idx)
    signal ob_x : oam8_t := (others => (others => '0'));
    attribute syn_ramstyle of ob_x : signal is "distributed_ram";
    signal ob_y : oam8_t := (others => (others => '0'));
    attribute syn_ramstyle of ob_y : signal is "distributed_ram";
    signal ob_f : oam2_t := (others => (others => '0'));
    attribute syn_ramstyle of ob_f : signal is "distributed_ram";
    signal ob_c : oam6_t := (others => (others => '0'));
    attribute syn_ramstyle of ob_c : signal is "distributed_ram";
    signal oam_we    : std_logic;
    signal oam_spr   : unsigned(5 downto 0);   -- vid_addr / 5
    signal oam_fld   : unsigned(2 downto 0);   -- vid_addr mod 5
    -- Escritura FINAL del OAM: la del CPU ($D800-$D802), la de la copia de la
    -- OAM sombra (que tiene prioridad mientras dura) o, durante el reset y el
    -- SETUP, la que oculta los sprites 32-47.
    signal oam_we_w  : std_logic;
    signal oam_spr_w : unsigned(5 downto 0);
    signal oam_fld_w : unsigned(2 downto 0);
    signal oam_d_w   : std_logic_vector(7 downto 0);
    signal hide_we   : std_logic;
    -- COPIA DE LA OAM SOMBRA (Fase 22): pendiente -> al entrar en el VBLANK
    -- recorre los 160 bytes, o 240 con oam_ext (1 por ciclo; la sombra
    -- entrega el dato al ciclo siguiente, por eso la escritura va retrasada
    -- 1 ciclo).
    signal cm_pend   : std_logic := '0';
    signal cm_act    : std_logic := '0';
    signal cm_idx    : unsigned(7 downto 0) := (others => '0');
    signal cm_spr    : unsigned(5 downto 0) := (others => '0');
    signal cm_fld    : unsigned(2 downto 0) := (others => '0');
    signal cm_we     : std_logic := '0';
    signal cm_spr_d  : unsigned(5 downto 0) := (others => '0');
    signal cm_fld_d  : unsigned(2 downto 0) := (others => '0');
    signal cm_last   : unsigned(7 downto 0) := to_unsigned(159, 8);
    signal ext_s1    : std_logic := '0';
    signal ext_s2    : std_logic := '0';
    -- ========================================================================
    -- LINE BUFFER DE SPRITES (hasta 16 sprites por linea)
    --   Durante el blank se recolectan los sprites que cruzan la linea; luego,
    --   en el barrido visible, se comparan todos contra el pixel actual.
    --   Cada entrada: X, tile, paleta, fila. X y escala en registros; el resto en RAM16.
    --   NSL=16: limite de 16 sprites por linea (comportamiento definido; antes 12).
    -- ========================================================================
    constant NSL : integer := 16;   -- sprites maximos por linea

    type lb_x_t   is array (0 to NSL-1) of unsigned(8 downto 0);
    type lb_pay_t is array (0 to 15) of std_logic_vector(19 downto 0);
    --   bit 19     = paleta(2) (bit 3 de FLAGS: paletas 4-7)
    --   bit 18..11 = tile (0..255) | 10 = prio | 9 = flipx | 8..7 = paleta(1:0)
    --   bit 6..4   = fila | 3..0 = X(3:0) (basta para el desplazamiento 0..15)
    signal lb_x    : lb_x_t := (others => (others => '0'));
    signal lb_scale: std_logic_vector(NSL-1 downto 0) := (others => '0');
    signal lb_pay  : lb_pay_t := (others => (others => '0'));
    attribute syn_ramstyle of lb_pay : signal is "distributed_ram";
    signal lb_we   : std_logic;
    signal lb_din  : std_logic_vector(19 downto 0);
    signal lb_dout : std_logic_vector(19 downto 0);
    signal lb_sel  : unsigned(3 downto 0);
    signal ev_sx   : unsigned(8 downto 0);
    signal ev_scale: std_logic;
    -- TRANSPARENCIA ENTRE SPRITES: mascara de opacidad de la fila de cada hueco
    --   (bit 0 = pixel mas a la izquierda, con FLIP_X ya aplicado).
    --   Se lee del banco de patrones al llenar el line buffer (1 ciclo despues).
    type lb_op_t is array (0 to NSL-1) of std_logic_vector(7 downto 0);
    signal lb_op   : lb_op_t := (others => (others => '0'));
    signal op_we   : std_logic := '0';
    signal op_slot : unsigned(3 downto 0) := (others => '0');
    signal op_fx   : std_logic := '0';
    signal lb_n    : unsigned(4 downto 0) := (others => '0');  -- cuantos hay (0..16)
    -- COLISION SPRITE <-> SPRITE (Fase 23)
    --   lb_idx : indice en el OAM (0..47) del sprite de cada hueco.
    --   lb_hit : bit i = el hueco i tiene un pixel OPACO en x0_log (lo mismo
    --            que usa la Fase 2 para elegir el sprite que se dibuja).
    --   Si hay 2 o mas, se marcan en la mascara los DOS de menor hueco (con 3
    --   sprites en el mismo pixel el tercero no se marca en ese pixel).
    type lb_idx_t is array (0 to NSL-1) of unsigned(5 downto 0);
    signal lb_idx   : lb_idx_t := (others => (others => '0'));
    signal lb_hit   : std_logic_vector(NSL-1 downto 0);
    signal sc_hit_r : std_logic_vector(NSL-1 downto 0) := (others => '0');
    signal sc_v     : std_logic := '0';
    signal sc_s1    : unsigned(5 downto 0) := (others => '0');
    signal sc_s2    : unsigned(5 downto 0) := (others => '0');
    signal sc_acc   : std_logic_vector(NSPR-1 downto 0) := (others => '0');
    signal sc_out   : std_logic_vector(NSPR-1 downto 0) := (others => '0');
    signal spr_hit_f: std_logic := '0';   -- STATUS bit 3
    -- IRQ de linea (Fase 23)
    signal irq_line_r   : unsigned(7 downto 0) := (others => '1');
    signal line_match_r : std_logic := '0';
    -- Fundido (Fase 24)
    type ftab_t is array (0 to 15) of unsigned(3 downto 0);
    function ftab_ident return ftab_t is
        variable t : ftab_t;
    begin
        for i in 0 to 15 loop t(i) := to_unsigned(i, 4); end loop;
        return t;
    end function;
    signal ftab     : ftab_t := ftab_ident;            -- componente -> componente
    signal fade_s1  : std_logic_vector(4 downto 0) := (others => '0');
    signal fade_s2  : std_logic_vector(4 downto 0) := (others => '0');
    signal fade_cur : std_logic_vector(4 downto 0) := (others => '0');
    signal fbusy    : std_logic := '0';
    signal fidx     : unsigned(3 downto 0) := (others => '0');
    signal facc     : unsigned(7 downto 0) := (others => '0');   -- c * k
    signal rgb_d    : std_logic_vector(11 downto 0) := (others => '0');
    signal rgb_f    : std_logic_vector(11 downto 0) := (others => '0');
    signal hs3, vs3, de3, hs4, vs4, de4 : std_logic := '1';
    signal h_tx1, h_tx2, v_tx1, v_tx2   : unsigned(9 downto 0) := (others => '0');

    -- Indicador de "line buffer listo": se pone a 1 cuando el barrido del OAM
    -- ha terminado (oam_scan >= NSPR). Mientras esta a 0, la Fase 2 NO debe
    -- leer el buffer (contiene datos de la linea anterior / basura).
    signal lb_ready : std_logic := '0';

    -- Barrido del OAM para llenar el line buffer. Fase 26: ocurre al final de
    -- la linea fisica ANTERIOR, en el margen derecho (h_cnt = SCAN_H ..
    -- SCAN_H+48), y evalua la linea logica de la linea fisica siguiente.
    -- Antes iba en h_cnt = 1..32, que con 48 sprites no cabia en el margen
    -- izquierdo (el pixel 0 se pide en h_cnt = 40).
    constant SCAN_H : integer := 684;   -- el margen empieza en 680
    signal lb_slot  : unsigned(3 downto 0) := (others => '0');
    signal oam_scan : unsigned(5 downto 0) := (others => '0');  -- 0..48

    -- Seleccion durante el barrido visible: se elige el sprite de mayor
    -- prioridad (menor indice en el line buffer) que cubre el pixel actual.
    signal lb_pick_x    : unsigned(3 downto 0) := (others => '0');   -- X de 9 bits
    signal lb_pick_pal  : std_logic_vector(2 downto 0) := (others => '0');
    signal lb_pick_prio : std_logic := '0';   -- 1 = sprite DETRAS del fondo
    signal lb_pick_fx   : std_logic := '0';   -- flip X
    signal lb_pick_scale: std_logic := '0';   -- 1 = dibujar a 2x
    signal lb_pick_ok   : std_logic := '0';

    -- Version RETRASADA 1 ciclo de la seleccion, para alinear con spr_pat_data
    -- (la BSRAM de patrones tiene 1 ciclo de latencia; sin este retardo, en el
    --  borde entre dos sprites distintos se mezcla el patron de uno con la X
    --  del otro -> linea de 1 pixel entre sprites compuestos).
    signal lb_pick_x_d    : unsigned(3 downto 0) := (others => '0');   -- X de 9 bits
    signal lb_pick_fx_d   : std_logic := '0';
    signal lb_pick_scale_d: std_logic := '0';
    signal lb_pick_ok_d   : std_logic := '0';
    signal x0_log_d       : unsigned(3 downto 0) := (others => '0');
    -- paleta del sprite retrasada 2 ciclos para alinearla con spr_pixcode
    -- (etapa A, N+2). Sin esto, la paleta (combinacional) se combinaba con un
    -- pixel de 2 ciclos antes -> parte del sprite cambiaba de color y parte no.
    signal spr_pal_a      : std_logic_vector(2 downto 0) := (others => '0');
    signal spr_pal_b      : std_logic_vector(2 downto 0) := (others => '0');

    signal line_y       : unsigned(7 downto 0) := (others => '0');

    -- ========================================================================
    -- COLISION SPRITE <-> TILE SOLIDO (punto = COLL_POINT del OAM)
    --   Durante el blanking vertical se recorren los 48 sprites y, para cada
    --   uno, se lee el atributo de la celda donde cae su punto de colision
    --   (byte +4 del OAM, campo COLL_POINT). Si el bit 4 del atributo (SOLIDO)
    --   esta a 1, se marca el flag de colision de ese sprite.
    --   NOTA: el centro del sprite solo es el caso COLL_POINT = $24.
    -- ========================================================================
    signal coll_phase    : integer range 0 to 1 := 0;   -- 0=idle, 1=barrido
    signal coll_idx      : unsigned(5 downto 0) := (others => '0');  -- 0..48
    signal coll_addr     : unsigned(10 downto 0) := (others => '0');
    signal coll_pending  : std_logic := '0';    -- lectura de atributo en curso
    signal attr_rd_addr  : unsigned(10 downto 0) := (others => '0');
    signal solid_hit     : std_logic := '0';   -- 1 si algun sprite toco tile solido

    -- Patron del sprite (banco spr_pat de 128 patrones de 8x8)
    signal spr_pat_addr : unsigned(10 downto 0) := (others => '0');  -- 0..2047
    signal spr_pat_data : std_logic_vector(15 downto 0) := (others => '0');

    -- Pixel de sprite, alineado al pipeline del fondo
    signal spr_pixcode  : std_logic_vector(1 downto 0) := (others => '0');
    signal spl_pal_sel2 : std_logic_vector(2 downto 0) := (others => '0');
    signal spr_pal_idx  : std_logic_vector(4 downto 0) := (others => '0');
    signal spr_rgb      : std_logic_vector(11 downto 0) := (others => '0');
    signal spr_active   : std_logic := '0';
    signal spr_prio1    : std_logic := '0';
    signal spr_prio2    : std_logic := '0';

    -- ========================================================================
    -- STATUS (registro de lectura $D803)
    --   VBLANK    : 1 mientras el barrido esta fuera de la zona visible
    --   OVERFLOW  : 1 si hubo mas sprites que huecos en el line buffer
    --   SOLID_HIT : 1 si algun sprite toco un tile solido
    --   ATENCION: NO son sticky. SOLID_HIT se recalcula entero al empezar cada
    --   barrido de colision (se limpia en v_cnt = V_VISIBLE) y
    --   OVERFLOW refleja el line buffer. Leer $D803 NO los limpia, pero tampoco
    --   acumulan eventos entre lecturas. Las entradas clear_stats no se usan.
    -- ========================================================================
    signal vblank_f     : std_logic := '0';
    signal overflow_f   : std_logic := '0';
    signal overflow_now : std_logic := '0';
    signal status_reg   : std_logic_vector(7 downto 0) := (others => '0');

    -- ========================================================================
    -- COMPONENTES
    -- ========================================================================
begin

    clk_pixel_o <= clk_pixel;

    -- ========================================================================
    -- CONTADORES DE TIMING
    -- ========================================================================
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                h_cnt <= (others => '0');
                v_cnt <= (others => '0');
            else
                if h_cnt = H_TOTAL - 1 then
                    h_cnt <= (others => '0');
                    if v_cnt = V_TOTAL - 1 then
                        v_cnt <= (others => '0');
                    else
                        v_cnt <= v_cnt + 1;
                    end if;
                else
                    h_cnt <= h_cnt + 1;
                end if;
            end if;
        end if;
    end process;

    hs     <= '0' when (h_cnt >= H_SYNC_ON) and (h_cnt <= H_SYNC_OFF) else '1';
    -- el sincronismo vertical cambia donde empieza el horizontal (CEA-861)
    vs     <= '0' when (v_cnt > V_SYNC_ON or (v_cnt = V_SYNC_ON and h_cnt >= H_SYNC_ON)) and
                       (v_cnt <= V_SYNC_OFF or (v_cnt = V_SYNC_OFF + 1 and h_cnt < H_SYNC_ON)) else '1';
    de     <= '1' when (h_cnt < H_VISIBLE) and (v_cnt < V_VISIBLE) else '0';
    margen <= '1' when (h_cnt < 40) or (h_cnt >= 680) else '0';

    -- ========================================================================
    -- POSICION LOGICA (combinacional, acotada) + SCROLL
    --   x0_world / y0_world : posicion en el MUNDO = pantalla + scroll.
    --   Para el sprite/celda se usa la posicion de MUNDO (asi el fondo se
    --   desplaza con la camara). Los sprites siguen en coordenadas de PANTALLA.
    -- ========================================================================
    -- sincronizacion de los registros de scroll (doble flop, clk_sys -> clk_pixel)
    --   y CAPTURA al inicio de frame: asi el scroll es ESTABLE durante todo el
    --   barrido (si cambiara a mitad de linea, el motor leeria celdas mezcladas
    --   y la imagen se romperia).
    process (clk_pixel)
        variable vline : integer;
    begin
        if rising_edge(clk_pixel) then
            scx_s1 <= sc_x_in;
            scx_s2 <= scx_s1;
            scy_s1 <= sc_y_in;
            scy_s2 <= scy_s1;
            scs_s1 <= sc_stride;
            scs_s2 <= scs_s1;
            rl0_s1 <= raster_line0;
            rl0_s2 <= rl0_s1;
            b2x_s1 <= band2_x;
            b2x_s2 <= b2x_s1;
            b2y_s1 <= band2_y;
            b2y_s2 <= b2y_s1;
            rl1_s1 <= raster_line1;
            rl1_s2 <= rl1_s1;
            b3x_s1 <= band3_x;
            b3x_s2 <= b3x_s1;
            b3y_s1 <= band3_y;
            b3y_s2 <= b3y_s1;

            vline := to_integer(v_cnt(9 downto 1));

            -- TRANSICIONES DE BANDA en el ULTIMO ciclo de cada linea
            --   (h_cnt = H_TOTAL-1), para que el prefetch de la linea siguiente
            --   ya use el scroll/banda correctos.

            -- Final del frame: volver a banda 0 (superior).
            if (h_cnt = H_TOTAL - 1) and (v_cnt = V_TOTAL - 1) then
                map_stride <= unsigned(scs_s2);
                if (rl0_s2 = x"FF") then
                    band_idx <= "01";
                    scroll_x <= unsigned(scx_s2);
                    scroll_y <= unsigned(scy_s2);
                else
                    band_idx <= "00";
                    scroll_x <= unsigned(b2x_s2);
                    scroll_y <= unsigned(b2y_s2);
                end if;
            -- Banda MEDIA (1): cruzar raster_line0.
            elsif (h_cnt = H_TOTAL - 1) and (v_cnt < V_VISIBLE) and (band_idx = "00") and
                  (rl0_s2 /= x"FF") and (vline >= to_integer(unsigned(rl0_s2))) then
                band_idx <= "01";
                scroll_x <= unsigned(scx_s2);
                scroll_y <= unsigned(scy_s2);
            -- Banda INFERIOR (2): cruzar raster_line1.
            elsif (h_cnt = H_TOTAL - 1) and (v_cnt < V_VISIBLE) and (band_idx = "01") and
                  (rl1_s2 /= x"FF") and (vline >= to_integer(unsigned(rl1_s2))) then
                band_idx <= "10";
                scroll_x <= unsigned(b3x_s2);
                scroll_y <= unsigned(b3y_s2);
            end if;

            -- TABLA POR LINEA (Fase 21): captura de X e Y de la linea siguiente
            -- y carga en el ultimo ciclo. Va DESPUES de las bandas: si la tabla
            -- de un eje esta activa, gana a la banda en ese eje. No se carga al
            -- terminar la ultima linea visible: durante el VBLANK (colision)
            -- queda el scroll de la linea 239.
            lsc_s1 <= ls_ctrl_in;
            lsc_s2 <= lsc_s1;
            if h_cnt = H_TOTAL - 3 then
                lsx_next <= ls_q;                 -- leido en H_TOTAL-4
            end if;
            if h_cnt = H_TOTAL - 2 then
                lsy_next <= ls_q;                 -- leido en H_TOTAL-3
            end if;
            if (h_cnt = H_TOTAL - 1) and
               ((v_cnt = V_TOTAL - 1) or (v_cnt < V_VISIBLE - 1)) then
                if lsc_s2(0) = '1' then
                    scroll_x <= unsigned(lsx_next);
                end if;
                if lsc_s2(1) = '1' then
                    scroll_y <= unsigned(lsy_next);
                end if;
            end if;
        end if;
    end process;

    -- Linea logica de la linea fisica SIGUIENTE (0 al acabar el frame)
    ls_nl    <= (others => '0') when v_cnt = V_TOTAL - 1 else
                resize(shift_right(resize(v_cnt, 11) + 1, 1), 8);
    -- Dir. de lectura: X (bit 8 = 0) salvo en H_TOTAL-3, que se lee la Y
    ls_raddr <= ('1' & ls_nl) when h_cnt = H_TOTAL - 3 else ('0' & ls_nl);

    -- cola y motor de repeticion (Fase 28)
    process (clk_pixel)
        variable n    : integer range 0 to 4;
        variable cnt  : unsigned(8 downto 0);
        variable pop  : std_logic;
    begin
        if rising_edge(clk_pixel) then
            n   := lsq_n;
            pop := '0';
            if lsr_busy = '1' then
                -- ultima linea de la peticion, o la 255 de su tabla
                if lsr_rem = 1 or lsr_addr(7 downto 0) = x"FF" then
                    lsr_busy <= '0';
                else
                    lsr_addr <= lsr_addr + 1;
                    lsr_rem  <= lsr_rem - 1;
                end if;
            elsif n > 0 then
                lsr_busy <= '1';
                lsr_addr <= lsq_addr(0);
                lsr_data <= lsq_data(0);
                lsr_rem  <= lsq_cnt(0);
                pop := '1';
            end if;
            if pop = '1' then
                for i in 0 to 2 loop
                    lsq_addr(i) <= lsq_addr(i + 1);
                    lsq_data(i) <= lsq_data(i + 1);
                    lsq_cnt(i)  <= lsq_cnt(i + 1);
                end loop;
                n := n - 1;
            end if;
            if ls_wr = '1' and n < 4 then
                if ls_cnt = x"00" then
                    cnt := to_unsigned(256, 9);
                else
                    cnt := resize(unsigned(ls_cnt), 9);
                end if;
                lsq_addr(n) <= unsigned(ls_addr);
                lsq_data(n) <= ls_data;
                lsq_cnt(n)  <= cnt;
                n := n + 1;
            end if;
            lsq_n <= n;
        end if;
    end process;

    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if lsr_busy = '1' then
                lstab(to_integer(lsr_addr)) <= lsr_data;
            end if;
            ls_q <= lstab(to_integer(ls_raddr));
        end if;
    end process;

    process (h_cnt, v_cnt, scroll_x, scroll_y)
        variable xi : integer;
        variable yi : integer;
    begin
        xi := to_integer(h_cnt(9 downto 1));
        if xi <= 20 then
            x0_log <= (others => '0');
        elsif xi >= 340 then
            x0_log <= to_unsigned(319, 9);
        else
            x0_log <= to_unsigned(xi - 20, 9);
        end if;

        yi := to_integer(v_cnt(9 downto 1));
        if yi > 239 then
            y0_log <= to_unsigned(239, 9);
        else
            y0_log <= to_unsigned(yi, 9);
        end if;
    end process;

    -- x0_spr = x0_log del ciclo siguiente, calculado con el h_cnt que viene
    --   (mismo reset y misma vuelta que el contador). Igual a x0_log en cada
    --   ciclo, sin la resta y las comparaciones en el camino de lb_hit.
    process (clk_pixel)
        variable hn : unsigned(9 downto 0);
        variable xi : integer;
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' or h_cnt = H_TOTAL - 1 then
                hn := (others => '0');
            else
                hn := h_cnt + 1;
            end if;
            xi := to_integer(hn(9 downto 1));
            if xi <= 20 then
                x0_spr <= (others => '0');
            elsif xi >= 340 then
                x0_spr <= to_unsigned(319, 9);
            else
                x0_spr <= to_unsigned(xi - 20, 9);
            end if;
        end if;
    end process;

    -- posicion de MUNDO = pantalla + scroll (11 bits, 0..2047)
    x0_world <= resize(x0_log, 11) + scroll_x;
    y0_world <= resize(y0_log, 11) + scroll_y;

    -- ========================================================================
    -- DIRECCION DE CELDA (combinacional) -> tilemap y atributos
    --   MAPA 64x32 (stride 64, potencia de 2 -> multiplicacion = shift, ~0 LUTs)
    --   cell_addr = (y_world/8 mod 32) * 64 + (x_world/8 mod 64)
    --             = (y_cell & x_cell)     (5 bits & 6 bits = 11 bits, 2048 celdas)
    --   El mapa es mas grande que la pantalla (40x30), habilitando scroll
    --   horizontal Y vertical por contenido extra (shooters H y V).
    -- ========================================================================
    x_cell    <= x0_world(10 downto 3) mod 64;
    y_cell    <= y0_world(10 downto 3) mod 32;
    cell_addr <= y_cell(4 downto 0) & x_cell(5 downto 0);

    -- ========================================================================
    -- PIPELINE ETAPA 1
    -- ========================================================================
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            row_t1  <= y0_world(2 downto 0);
            bitidx1 <= x0_world(2 downto 0);
            attr_d1 <= attr_dout;
            margen1 <= margen;
            hs1 <= hs;
            vs1 <= vs;
            de1 <= de;
        end if;
    end process;

    -- FLIP_Y del tile (bit 6 del atributo): attr_dout es de la MISMA celda que
    --   tile_dout (los dos bancos se leen con cell_addr en el mismo ciclo), asi
    --   que la fila se invierte aqui, al formar la direccion del patron.
    --   BANCO de tiles (bit 3 del atributo): noveno bit del indice de tile
    --   (tiles 256-511). Tambien es de la misma celda, en el mismo ciclo.
    row_f    <= not row_t1 when attr_dout(6) = '1' else row_t1;
    pat_addr <= attr_dout(3) & (shift_left(resize(unsigned(tile_dout), 11), 3) + resize(row_f, 11));

    -- ========================================================================
    -- PIPELINE ETAPA 2
    -- ========================================================================
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            bitidx2 <= bitidx1;
            margen2 <= margen1;
            hs2 <= hs1;
            vs2 <= vs1;
            de2 <= de1;
        end if;
    end process;

    -- ========================================================================
    -- INICIALIZACION DE LA VRAM
    --   Fase 0: tilemap        -> columna mod 4 (damero, marco, diagonal, solido)
    --   Fase 1: atributos      -> misma paleta que el tile (0..3)
    --   Fase 2: patrones fondo -> 8 tiles x 8 filas = 64 palabras
    --   Fase 3: patron sprite  -> 1 sprite x 8 filas = 8 palabras (un cuadrado)
    -- ========================================================================
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                init_phase   <= 0;
                init_cnt     <= 0;
                col_cnt      <= 0;
                init_done    <= '0';
                setup_latch  <= '0';
            elsif setup_req = '1' then
                -- PULSO DE SETUP (ya sincronizado por video_bus): reiniciar la
                -- secuencia de inicializacion. Las escrituras del CPU a la VRAM
                -- quedan ignoradas mientras init_done='0' (ver mascara cpu_we_*),
                -- asi no pueden corromper el setup. setup_latch = 1 fuerza datos
                -- "limpios" (no demo).
                init_phase  <= 0;
                init_cnt    <= 0;
                col_cnt     <= 0;
                init_done   <= '0';
                setup_latch <= '1';
            elsif init_done = '0' then
                if init_phase = 0 then
                    -- Limpia TODO el tilemap (2048 celdas del banco), no solo
                    -- las 1200 visibles: asi el setup tambien deja limpio el
                    -- area del mapa que el scroll puede mostrar.
                    if init_cnt = 2047 then
                        init_phase <= 1;
                        init_cnt   <= 0;
                        col_cnt    <= 0;
                    else
                        init_cnt <= init_cnt + 1;
                        if col_cnt = 39 then
                            col_cnt <= 0;
                        else
                            col_cnt <= col_cnt + 1;
                        end if;
                    end if;
                elsif init_phase = 1 then
                    -- Limpia TODOS los atributos (2048).
                    if init_cnt = 2047 then
                        init_phase <= 2;
                        init_cnt   <= 0;
                    else
                        init_cnt <= init_cnt + 1;
                    end if;
                elsif init_phase = 2 then
                    -- tiles graficos de demo: 8 tiles x 8 filas = 64 filas
                    if init_cnt = 63 then
                        init_phase <= 3;
                        init_cnt   <= 0;
                    else
                        init_cnt <= init_cnt + 1;
                    end if;
                elsif init_phase = 3 then
                    -- 3 patrones de sprite (24 filas, 0..23)
                    if init_cnt = 23 then
                        init_phase <= 4;
                        init_cnt   <= 0;
                    else
                        init_cnt <= init_cnt + 1;
                    end if;
                else
                    -- init_phase = 4: expansion de la FUENTE.
                    -- Se cuentan 772 ciclos: 768 filas utiles + 4 de margen para
                    -- cubrir la latencia de la BSRAM de fuente (2 de entrada,
                    -- 2 de salida) sin perder filas.
                    if init_cnt = 771 then
                        init_done   <= '1';
                        setup_latch <= '0';   -- fin del setup (si era setup)
                    else
                        init_cnt <= init_cnt + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

    wr_tile <= '1' when (init_done = '0') and (init_phase = 0) else '0';
    wr_attr <= '1' when (init_done = '0') and (init_phase = 1) else '0';
    -- fase 2: patrones de tiles 0..7 (8 tiles x 8 filas = 64 palabras).
    -- fase 4: expansion de la fuente. Solo se escribe mientras el contador
    -- retrasado apunta dentro del rango de la fuente (0..767).
    wr_pat  <= '1' when (init_done = '0') and (init_phase = 2) else
               '1' when (init_done = '0') and (init_phase = 4)
                        and (font_cnt_d2 < 768) else
               '0';
    wr_spr  <= '1' when (init_done = '0') and (init_phase = 3) else '0';

    -- ========================================================================
    -- MUX del puerto A (combinacional): durante init usa init_cnt/dato de init;
    -- despues usa la direccion/dato del CPU, que QUEDAN ASENTADOS en registros
    -- de forma estable mientras cpu_we_* este activo (mismo flanco).
    -- ========================================================================
    -- direccion de LECTURA de la fuente: recorre 0..1023 (char*8+fila)
    font_init_addr <= to_unsigned(init_cnt, 10);

    -- Retardo de 1 ciclo para alinear la LECTURA de la fuente (latencia BSRAM)
    -- con la ESCRITURA en pat_arr: pedimos en N, el dato llega en N+1.
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                font_row_d <= (others => '0');
                font_pa_d  <= '0';
            else
                font_row_d <= font_dout(7 downto 0);
                -- font_row_d captura font_arr[k] en el ciclo k+2; para alinear la
                -- direccion de escritura con ese dato, se retrasa init_cnt DOS
                -- ciclos (font_cnt_d2 = k cuando font_row_d = font_arr[k]).
                font_cnt_d  <= to_unsigned(init_cnt, 11);
                font_cnt_d2 <= font_cnt_d;
                if (init_done = '0') and (init_phase = 4) then
                    font_pa_d <= '1';
                else
                    font_pa_d <= '0';
                end if;
            end if;
        end if;
    end process;

    -- La init/setup solo escribe en el BANCO 0 de patrones de fondo (bit 11 = 0):
    -- el banco 1 (tiles 256-511) no lo toca nunca.
    wr_addr <= std_logic_vector(to_unsigned(init_cnt, 12))
               when (init_done = '0') and (init_phase /= 4) else
               cpu_wr_addr when init_done = '1' else
               -- fase 4: tile = ASCII ($20 + char) -> dir = tile*8 + fila.
               -- Se usa font_cnt_d2 (init_cnt retrasado 2 ciclos) para alinear
               -- con la llegada del dato de la BSRAM de fuente (font_row_d).
               '0' & std_logic_vector(to_unsigned(256, 11) + font_cnt_d2);

    process (init_phase, init_cnt, col_cnt, init_done, cpu_wr_data, font_row_d, font_color_in, setup_latch)
        variable t  : integer range 0 to 7;
        variable r  : integer range 0 to 7;
        variable p0 : std_logic_vector(7 downto 0);
        variable p1 : std_logic_vector(7 downto 0);
    begin
        wr_data <= (others => '0');
        t := 0;
        r := 0;
        p0 := (others => '0');
        p1 := (others => '0');
        if init_done = '1' then
            -- El CPU manda: dato completo de 16 bits.
            wr_data <= cpu_wr_data;
        elsif setup_latch = '1' and init_phase /= 4 then
            -- SETUP: limpiar tilemap/atributos/patrones/sprites a 0.
            -- (La fase 4 SI re-expande la fuente, ver abajo.)
            wr_data <= (others => '0');
        elsif init_phase = 4 then
            -- FUENTE: expandir el byte 1bpp de font_arr (font_row_d) a 2bpp
            -- planar. El color de la fuente lo elige font_color_in ($D818):
            --   plano0 = byte AND MASK_LO[color]
            --   plano1 = byte AND MASK_HI[color]
            --   (se ejecuta igual en init de arranque y en setup)
            wr_data(7 downto 0)  <= font_row_d and MASK_LO(to_integer(unsigned(font_color_in)));
            wr_data(15 downto 8) <= font_row_d and MASK_HI(to_integer(unsigned(font_color_in)));
        elsif init_phase = 3 then
            -- 3 patrones de sprite 8x8, cada uno MULTICOLOR (plano 0 + plano 1).
            --   patron 0 (TILE 0): una "cara" (color 1 = cara, color 2 = ojos)
            --   patron 1 (TILE 1): un rombo (color 1 = borde, color 3 = centro)
            --   patron 2 (TILE 2): una "X" (color 1 = X, color 3 = centro)
            --   plano0 = p0, plano1 = p1. pixcode = p1 & p0 -> color 0..3.
            t := init_cnt / 8;   -- patron 0..2
            r := init_cnt mod 8; -- fila 0..7
            case t is
                when 0 =>        -- CARA
                    case r is
                        when 0 => p0 := x"3C"; p1 := x"00";
                        when 1 => p0 := x"7E"; p1 := x"00";
                        when 2 => p0 := x"FF"; p1 := x"00";
                        when 3 => p0 := x"DB"; p1 := x"24"; -- ojos (color 2)
                        when 4 => p0 := x"FF"; p1 := x"00";
                        when 5 => p0 := x"81"; p1 := x"7E"; -- boca (color 3)
                        when 6 => p0 := x"7E"; p1 := x"00";
                        when others => p0 := x"3C"; p1 := x"00";
                    end case;
                when 1 =>        -- ROMBO
                    case r is
                        when 0 => p0 := x"18"; p1 := x"00";
                        when 1 => p0 := x"3C"; p1 := x"00";
                        when 2 => p0 := x"7E"; p1 := x"00";
                        when 3 => p0 := x"FF"; p1 := x"00";
                        when 4 => p0 := x"7E"; p1 := x"81";
                        when 5 => p0 := x"7E"; p1 := x"00";
                        when 6 => p0 := x"3C"; p1 := x"00";
                        when others => p0 := x"18"; p1 := x"00";
                    end case;
                when others =>   -- X
                    case r is
                        when 0 => p0 := x"81"; p1 := x"00";
                        when 1 => p0 := x"C3"; p1 := x"00";
                        when 2 => p0 := x"66"; p1 := x"00";
                        when 3 => p0 := x"3C"; p1 := x"C3";
                        when 4 => p0 := x"3C"; p1 := x"C3";
                        when 5 => p0 := x"66"; p1 := x"00";
                        when 6 => p0 := x"C3"; p1 := x"00";
                        when others => p0 := x"81"; p1 := x"00";
                    end case;
            end case;
            wr_data(7 downto 0)  <= p0;
            wr_data(15 downto 8) <= p1;
        elsif init_phase < 2 then
            -- tilemap y atributos: fondo de texto.
            --   fase 0 (tilemap)  -> $20 (espacio) = fondo negro liso
            --   fase 1 (attr)     -> 0 = paleta de TEXTO
            if init_phase = 0 then
                wr_data(7 downto 0) <= x"20";
            else
                wr_data(7 downto 0) <= x"00";
            end if;
        else
            -- init_phase = 2: 8 TILES GRAFICOS de demo (tiles $00..$07).
            --   t = tile (0..7), r = fila (0..7). p0 = plano0, p1 = plano1.
            --   p1:p0 = color 0..3.  Formas con fondo (color 0 transparente).
            t := init_cnt / 8;
            r := init_cnt mod 8;
            case t is
                when 0 =>        -- TIERRA solida (color 1) con textura (color 2)
                    case r is
                        when 0 => p0 := x"FF"; p1 := x"00";
                        when 1 => p0 := x"FF"; p1 := x"10";
                        when 2 => p0 := x"FF"; p1 := x"00";
                        when 3 => p0 := x"F7"; p1 := x"00";
                        when 4 => p0 := x"FF"; p1 := x"00";
                        when 5 => p0 := x"EF"; p1 := x"10";
                        when 6 => p0 := x"DF"; p1 := x"00";
                        when others => p0 := x"FF"; p1 := x"00";
                    end case;
                when 1 =>        -- CESPED solido (color 1) con borde (color 2)
                    if (r = 0) or (r = 1) then
                        p0 := x"00"; p1 := x"FF";
                    else
                        p0 := x"FF"; p1 := x"00";
                    end if;
                when 2 =>        -- COPA DE ARBOL (color 1, solida)
                    case r is
                        when 0 => p0 := x"3C"; p1 := x"00";
                        when 1 => p0 := x"7E"; p1 := x"00";
                        when 2 => p0 := x"FF"; p1 := x"00";
                        when 3 => p0 := x"FF"; p1 := x"00";
                        when 4 => p0 := x"FF"; p1 := x"00";
                        when 5 => p0 := x"FF"; p1 := x"00";
                        when 6 => p0 := x"7E"; p1 := x"00";
                        when others => p0 := x"3C"; p1 := x"00";
                    end case;
                when 3 =>        -- TRONCO (color 1 = marron)
                    p0 := x"18"; p1 := x"00";
                when 4 =>        -- NUBE (blanca, forma redondeada)
                    case r is
                        when 0 => p0 := x"00"; p1 := x"00";
                        when 1 => p0 := x"38"; p1 := x"38";
                        when 2 => p0 := x"7C"; p1 := x"7C";
                        when 3 => p0 := x"FE"; p1 := x"FE";
                        when 4 => p0 := x"FF"; p1 := x"FF";
                        when 5 => p0 := x"FF"; p1 := x"FF";
                        when 6 => p0 := x"FE"; p1 := x"FE";
                        when others => p0 := x"7C"; p1 := x"7C";
                    end case;
                when 5 =>        -- PIEDRA (fondo tierra color 1, piedra color 2)
                    case r is
                        when 0 => p0 := x"FF"; p1 := x"00";
                        when 1 => p0 := x"FF"; p1 := x"18";
                        when 2 => p0 := x"FF"; p1 := x"3C";
                        when 3 => p0 := x"FF"; p1 := x"7E";
                        when 4 => p0 := x"FF"; p1 := x"7E";
                        when 5 => p0 := x"FF"; p1 := x"3C";
                        when 6 => p0 := x"FF"; p1 := x"18";
                        when others => p0 := x"FF"; p1 := x"00";
                    end case;
                when 6 =>        -- PIEDRA 2 (color 1 + 2)
                    case r is
                        when 0 => p0 := x"00"; p1 := x"00";
                        when 1 => p0 := x"18"; p1 := x"18";
                        when 2 => p0 := x"3C"; p1 := x"18";
                        when 3 => p0 := x"7E"; p1 := x"18";
                        when 4 => p0 := x"7E"; p1 := x"18";
                        when 5 => p0 := x"3C"; p1 := x"18";
                        when 6 => p0 := x"18"; p1 := x"18";
                        when others => p0 := x"00"; p1 := x"00";
                    end case;
                when others =>   -- MATOJO (color 2, solido)
                    p0 := x"00"; p1 := x"FF";
            end case;
            wr_data(7 downto 0)  <= p0;
            wr_data(15 downto 8) <= p1;
        end if;
    end process;

    -- ========================================================================
    -- LOGICA DE ESCRITURA DEL CPU
    --   vid_we es un pulso de 1 ciclo de clk_pixel. Se registran DIRECTAMENTE
    --   la direccion y el dato de la VRAM en el MISMO flanco en que se activa
    --   el enable de escritura, de modo que la VRAM (que muestrea en ese mismo
    --   flanco) ve la direccion y el dato correctos. Sin registros intermedios
    --   que introduzcan carreras.
    --
    --   areas:
    --     "00" tilemap   -> escritura del byte
    --     "01" atributos -> escritura del byte
    --     "10" patrones fondo -> pat_hi=0 retiene plano 0, pat_hi=1 escribe
    --                             la palabra completa (16 bits)
    --     "11" vid_spr=0  -> OAM (indice = vid_addr[7:0], 0..239)
    --     "11" vid_spr=1  -> patrones de sprite: pat_hi=0 retiene plano 0,
    --                        pat_hi=1 escribe la palabra completa
    -- ========================================================================
    -- ---- Escritura del OAM: direccion lineal -> (sprite, campo) ----
    process (vid_addr)
        variable h, sum, q5 : integer range 0 to 127;
    begin
        -- a = 16h+l  ->  a/5 = 3h + (h+l)/5 ;  a mod 5 = (h+l) mod 5
        --   (a <= 239: h <= 14, h+l <= 29)
        h   := to_integer(unsigned(vid_addr(7 downto 4)));
        sum := h + to_integer(unsigned(vid_addr(3 downto 0)));
        if    sum >= 25 then q5 := 5;
        elsif sum >= 20 then q5 := 4;
        elsif sum >= 15 then q5 := 3;
        elsif sum >= 10 then q5 := 2;
        elsif sum >= 5  then q5 := 1;
        else                 q5 := 0;
        end if;
        oam_fld <= resize(to_unsigned(sum, 5) - to_unsigned(q5 * 5, 5), 3);
        oam_spr <= resize(to_unsigned(h * 3 + q5, 7), 6);
    end process;
    oam_we <= '1' when rst_n = '1' and vid_we = '1' and init_done = '1'
                   and vid_area = "11" and vid_spr = '0'
                   and unsigned(vid_addr(7 downto 0)) < 240 else '0';
    -- Ocultar los sprites 32-47 (Fase 26): en los 16 primeros ciclos de la
    -- secuencia de init (reset y SETUP) se escribe Y = $FF en cada uno. Los
    -- sprites 0-31 no se tocan, como siempre.
    hide_we <= '1' when init_done = '0' and init_phase = 0 and init_cnt < 16 else '0';
    -- Copia de la OAM sombra (Fase 22)
    sh_raddr <= std_logic_vector(cm_idx);
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            ext_s1 <= oam_ext;
            ext_s2 <= ext_s1;
            if rst_n = '0' then
                cm_pend <= '0';
                cm_act  <= '0';
                cm_we   <= '0';
            else
                if oam_commit = '1' then
                    cm_pend <= '1';
                end if;
                -- el dato de cm_idx llega al ciclo siguiente: escribir entonces
                cm_we    <= cm_act;
                cm_spr_d <= cm_spr;
                cm_fld_d <= cm_fld;
                if cm_act = '1' then
                    if cm_idx = cm_last then
                        cm_act <= '0';
                    else
                        cm_idx <= cm_idx + 1;
                        if cm_fld = 4 then
                            cm_fld <= (others => '0');
                            cm_spr <= cm_spr + 1;
                        else
                            cm_fld <= cm_fld + 1;
                        end if;
                    end if;
                elsif cm_pend = '1' and init_done = '1' and
                      v_cnt = V_VISIBLE and h_cnt = 0 then
                    -- empieza el VBLANK: copiar
                    cm_act  <= '1';
                    cm_pend <= '0';
                    cm_idx  <= (others => '0');
                    cm_spr  <= (others => '0');
                    cm_fld  <= (others => '0');
                    if ext_s2 = '1' then
                        cm_last <= to_unsigned(239, 8);
                    else
                        cm_last <= to_unsigned(159, 8);
                    end if;
                end if;
            end if;
        end if;
    end process;

    oam_we_w  <= '1'      when cm_we = '1' or hide_we = '1' else oam_we;
    oam_spr_w <= cm_spr_d when cm_we = '1' else
                 "10" & to_unsigned(init_cnt mod 16, 4) when hide_we = '1' else
                 oam_spr;
    oam_fld_w <= cm_fld_d when cm_we = '1' else
                 "001"    when hide_we = '1' else
                 oam_fld;
    oam_d_w   <= sh_rdata when cm_we = '1' else
                 x"FF"    when hide_we = '1' else
                 vid_data;

    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if oam_we_w = '1' and oam_fld_w = 0 then
                oa_x(to_integer(oam_spr_w)) <= oam_d_w;
                ob_x(to_integer(oam_spr_w)) <= oam_d_w;
            end if;
            if oam_we_w = '1' and oam_fld_w = 1 then
                oa_y(to_integer(oam_spr_w)) <= oam_d_w;
                ob_y(to_integer(oam_spr_w)) <= oam_d_w;
            end if;
            if oam_we_w = '1' and oam_fld_w = 2 then
                oa_t(to_integer(oam_spr_w)) <= oam_d_w;              -- TILE 0..255
            end if;
            if oam_we_w = '1' and oam_fld_w = 3 then
                oa_f(to_integer(oam_spr_w)) <= oam_d_w;
                ob_f(to_integer(oam_spr_w)) <= oam_d_w(4) & oam_d_w(2);
            end if;
            if oam_we_w = '1' and oam_fld_w = 4 then
                ob_c(to_integer(oam_spr_w)) <= oam_d_w(5 downto 0);
            end if;
        end if;
    end process;

    process (clk_pixel)
        variable we_t   : std_logic;
        variable we_a   : std_logic;
        variable we_p   : std_logic;
        variable we_s   : std_logic;
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                pat_lo      <= (others => '0');
                spr_lo      <= (others => '0');
                cpu_we_tile <= '0';
                cpu_we_attr <= '0';
                cpu_we_pat  <= '0';
                cpu_we_spr  <= '0';
                cpu_wr_addr <= (others => '0');
                cpu_wr_data <= (others => '0');
            else
                we_t := '0';
                we_a := '0';
                we_p := '0';
                we_s := '0';

                -- BLOQUEO durante init/setup: mientras la secuencia de
                -- inicializacion (o el setup por hardware) esta en curso
                -- (init_done='0'), las escrituras del CPU a la VRAM y al OAM
                -- se IGNORAN, para que no corrompan el estado que escribe la
                -- FSM. El CPU puede escribir scroll/paleta igual (no pasan
                -- por aqui).
                if vid_we = '1' and init_done = '1' then
                    -- bit 11 = banco de patrones de fondo; solo cuenta en el area 10
                    if vid_area = "10" then
                        cpu_wr_addr <= vid_bank & vid_addr;
                    else
                        cpu_wr_addr <= '0' & vid_addr;
                    end if;

                    if vid_area = "00" then
                        cpu_wr_data <= (15 downto 8 => '0') & vid_data;
                        we_t := '1';
                    elsif vid_area = "01" then
                        cpu_wr_data <= (15 downto 8 => '0') & vid_data;
                        we_a := '1';
                    elsif vid_area = "10" then
                        -- patrones de FONDO
                        if vid_hi = '0' then
                            pat_lo <= vid_data;
                        else
                            cpu_wr_data <= vid_data & pat_lo;
                            we_p := '1';
                        end if;
                    else
                        -- area "11"
                        if vid_spr = '0' then
                            -- OAM (registros, 32 sprites x 5 bytes = 160)
                            null;   -- OAM: ver proceso de escritura del OAM
                        else
                            -- patrones de SPRITE
                            if vid_hi = '0' then
                                spr_lo <= vid_data;
                            else
                                cpu_wr_data <= vid_data & spr_lo;
                                we_s := '1';
                            end if;
                        end if;
                    end if;
                end if;

                cpu_we_tile <= we_t;
                cpu_we_attr <= we_a;
                cpu_we_pat  <= we_p;
                cpu_we_spr  <= we_s;

                -- LECTURA (Fase 27): ciclo del pulso = escritura (si la hay);
                -- 1: direccion de lectura en el puerto A; 2: la BSRAM la lee;
                -- 3: se captura y se avisa con vid_rdone.
                if vid_rd = '1' and init_done = '1' then
                    rd_st <= 1;
                elsif rd_st = 1 then
                    if vid_area = "10" then
                        cpu_wr_addr <= vid_bank & vid_raddr;
                    else
                        cpu_wr_addr <= '0' & vid_raddr;
                    end if;
                    rd_st <= 2;
                elsif rd_st = 2 then
                    rd_st <= 3;
                elsif rd_st = 3 then
                    case vid_area is
                        when "00"   => rword_r <= x"00" & tile_qa;
                        when "01"   => rword_r <= x"00" & attr_qa;
                        when "10"   => rword_r <= pat_qa;
                        when others =>
                            if vid_spr = '1' then
                                rword_r <= spr_qa;
                            else
                                rword_r <= (others => '0');   -- OAM: no se lee
                            end if;
                    end case;
                    rdone_r <= not rdone_r;
                    rd_st <= 0;
                end if;
            end if;
        end if;
    end process;
    vid_rword <= rword_r;
    vid_rdone <= rdone_r;

    -- ========================================================================
    -- MUX de lectura de atributo: durante el barrido de colision (blanking
    -- vertical) el puerto B lee la celda del CENTRO del sprite; el resto del
    -- tiempo lee la celda del fondo (cell_addr).
    -- ========================================================================
    attr_rd_addr <= coll_addr when (coll_phase = 1) else cell_addr;

    -- ========================================================================
    -- BARRIDO DE COLISION SPRITE<->TILE SOLIDO (punto = COLL_POINT)
    --   Ocurre una vez por frame, durante el blanking vertical (v_cnt >= V_VISIBLE),
    --   momento en el que el fondo no dibuja y el puerto B de atributos esta libre.
    --   Para cada sprite (0..47):
    --     punto = (sx + dx, sy + dy)   con (dx,dy) = COLL_POINT (byte +4 del OAM)
    --     celda = ((punto_x + scroll_x)/8 mod 64) + ((punto_y + scroll_y)/8 mod 32)*64
    --   El SCROLL se aplica igual que en el dibujado (x0_world/y0_world), para que
    --   el punto de colision caiga sobre la MISMA celda que se ve en pantalla.
    --   LIMITACION: el barrido usa la senal scroll_x/scroll_y, que es UNICA y se
    --   reescribe en cada transicion de banda (ver el proceso de bandas). Al correr
    --   en VBLANK, su valor es el de la ULTIMA banda dibujada (la INFERIOR si hay
    --   split). Con split de raster y sprites repartidos entre bandas, solo aciertan
    --   los de esa ultima banda. Sin split (scroll unico) la colision es exacta.
    --   Si SCALE2X esta activo, (dx,dy) se escalan a 0..15 (7 -> 15).
    --   Los sprites 0-31 NO se filtran por Y: aunque Y >= 248, un sprite
    --   "deshabilitado" para dibujar SI puede activar SOLID_HIT (como siempre).
    --   Los 32-47 (Fase 26) solo cuentan si estan en pantalla (Y < 240): asi
    --   un programa de 32 sprites, que los deja ocultos, no ve colisiones de
    --   sprites que no conoce.
    --   La BSRAM de atributo tiene 1 ciclo de latencia: se pide en el ciclo N y
    --   se captura el resultado en N+1.
    -- ========================================================================
    process (clk_pixel)
        variable csx : unsigned(8 downto 0);   -- punto X de 9 bits (0..319+)
        variable csy : unsigned(7 downto 0);
        variable cwx : unsigned(10 downto 0);  -- punto X de MUNDO (pantalla+scroll)
        variable cwy : unsigned(10 downto 0);  -- punto Y de MUNDO (pantalla+scroll)
        variable xce : unsigned(5 downto 0);
        variable yce : unsigned(4 downto 0);
        variable sdx : unsigned(2 downto 0);
        variable sdy : unsigned(2 downto 0);
        variable pdx : unsigned(3 downto 0);
        variable pdy : unsigned(3 downto 0);
        variable ox  : integer;
        variable oy  : integer;
        variable cix : integer;
        variable osp2 : std_logic;
        variable ocp  : std_logic_vector(5 downto 0);
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                coll_phase   <= 0;
                coll_idx     <= (others => '0');
                coll_addr    <= (others => '0');
                coll_pending <= '0';
                solid_hit    <= '0';
            elsif coll_phase = 0 then
                -- esperar el inicio del blanking vertical
                if v_cnt = V_VISIBLE and h_cnt = 0 then
                    coll_phase   <= 1;
                    coll_idx     <= (others => '0');
                    coll_pending <= '0';
                    solid_hit    <= '0';
                end if;
            else
                -- coll_phase = 1: barrido de los 48 sprites
                if coll_pending = '1' then
                    -- el dato del atributo ya esta disponible; capturar bit 4
                    if attr_dout(4) = '1' then
                        solid_hit <= '1';
                    end if;
                    coll_pending <= '0';
                else
                    if coll_idx = NSPR then
                        -- fin del barrido
                        coll_phase <= 0;
                    else
                        cix := to_integer(coll_idx);
                        ox  := to_integer(unsigned(std_logic_vector'(ob_f(cix)(0) & ob_x(cix))));
                        oy  := to_integer(unsigned(ob_y(cix)));
                        osp2 := ob_f(cix)(1);
                        ocp  := ob_c(cix);

                        -- (COLISION SPRITE<->TILE con auto-escala C+)
                        sdx := unsigned(ocp(2 downto 0));
                        sdy := unsigned(ocp(5 downto 3));
                        if osp2 = '1' then
                            -- 2x: escala (dx 0..6 -> *2 ; dx=7 -> 15)
                            if sdx = 7 then
                                pdx := to_unsigned(15, 4);
                            else
                                pdx := resize(sdx(2 downto 0) & '0', 4);
                            end if;
                            if sdy = 7 then
                                pdy := to_unsigned(15, 4);
                            else
                                pdy := resize(sdy(2 downto 0) & '0', 4);
                            end if;
                        else
                            pdx := resize(sdx, 4);
                            pdy := resize(sdy, 4);
                        end if;
                        csx := to_unsigned(ox, 9) + resize(pdx, 9);
                        csy := to_unsigned(oy, 8) + resize(pdy, 8);
                        -- paso a coordenadas de MUNDO: se suma el scroll igual que
                        -- en el dibujado (x0_world/y0_world), para que la celda
                        -- leida sea la que realmente se ve bajo el punto.
                        cwx := resize(csx, 11) + scroll_x;
                        cwy := resize(csy, 11) + scroll_y;
                        xce := resize(cwx(10 downto 3) mod 64, 6);  -- celda X /8 (0..63)
                        yce := resize(cwy(10 downto 3) mod 32, 5);  -- celda Y /8 (0..31)
                        -- celda = y_celda * 64 + x_celda
                        coll_addr <= yce & xce;
                        if coll_idx(5) = '1' and unsigned(ob_y(cix)) >= 240 then
                            coll_pending <= '0';     -- 32-47 oculto: no cuenta
                        else
                            coll_pending <= '1';
                        end if;
                        coll_idx <= coll_idx + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;


    -- ========================================================================
    -- PALETA ESCRIBIBLE (Fase 13)
    --   Escritura sincronizada (pulso pal_wr de 1 ciclo de clk_pixel, ya en
    --   dominio de video desde video_bus).
    --     pal_ptr(4) = 0 -> banco de FONDO (pal_bg), 1 -> SPRITE (pal_spr)
    --     indice en el banco = pal_ptr(5) & pal_ptr(3:0)  (0..31)
    --     (0-15 fondo 0-3, 16-31 sprite 0-3, 32-47 fondo 4-7, 48-63 sprite 4-7)
    --   La entrada se escribe combinando pal_hi(3:0) & pal_lo(7:0) = 12 bits.
    --   El auto-incremento del puntero lo gestiona video_bus.
    -- ========================================================================
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if pal_wr = '1' then
                if pal_ptr(4) = '0' then
                    pal_bg(to_integer(unsigned(pal_ptr(5) & pal_ptr(3 downto 0)))) <=
                        pal_hi & pal_lo;
                    if pal_ptr = "001111" then
                        bg_color <= pal_hi & pal_lo;   -- copia de BG_COLOR
                    end if;
                else
                    pal_spr(to_integer(unsigned(pal_ptr(5) & pal_ptr(3 downto 0)))) <=
                        pal_hi & pal_lo;
                end if;
            end if;
        end if;
    end process;

    -- ========================================================================
    -- VRAM
    --   El puerto A se multiplexa: durante la inicializacion (init_done='0')
    --   escribe el bloque de init; despues, el CPU. Como ambos dominios son
    --   el mismo clk_pixel, no hay conflicto de reloj.
    -- ========================================================================
    vram : entity work.video_vram
        port map (
            clk_a   => clk_pixel,
            wr_tile => wr_tile or cpu_we_tile,
            wr_attr => wr_attr or cpu_we_attr,
            wr_pat  => wr_pat  or cpu_we_pat,
            wr_spr  => wr_spr  or cpu_we_spr,
            wr_addr => wr_addr,
            wr_data => wr_data,
            tile_data_a => tile_qa,
            attr_data_a => attr_qa,
            pat_data_a  => pat_qa,
            spr_data_a  => spr_qa,

            clk_b       => clk_pixel,
            tile_addr_b => std_logic_vector(cell_addr),
            tile_data_b => tile_dout,
            attr_addr_b => std_logic_vector(attr_rd_addr),
            attr_data_b => attr_dout,
            pat_addr_b  => std_logic_vector(pat_addr),
            pat_data_b  => pat_dout,
            spr_addr_b  => std_logic_vector(spr_pat_addr),
            spr_data_b  => spr_pat_data,

            font_addr_b => std_logic_vector(font_init_addr),
            font_data_b => font_dout
        );

    -- ========================================================================
    -- EXTRACCION DEL PIXEL
    -- ========================================================================
    -- FLIP_X del tile (bit 5 del atributo, alineado en attr_d1): invertir el
    --   indice de bit dentro de la fila del patron.
    bitidx_f <= not bitidx2 when attr_d1(5) = '1' else bitidx2;
    pixcode <= pat_dout(15 - to_integer(bitidx_f)) & pat_dout(7 - to_integer(bitidx_f));
    pal_idx <= attr_d1(2 downto 0) & pixcode;          -- 8 paletas de fondo
    pal_rgb <= pal_bg(to_integer(unsigned(pal_idx)));

    -- ========================================================================
    -- EVALUADOR DE SPRITES CON LINE BUFFER
    --   Fase 1 (margen derecho, h_cnt = SCAN_H+1 .. SCAN_H+48): recorrer los
    --   48 sprites del OAM y guardar en el line buffer los que cruzan la
    --   linea fisica SIGUIENTE (hasta 16).
    --   Fase 2 (visible): recorrer el line buffer combinacionalmente y elegir
    --   el primer sprite (menor indice) que cubre el pixel actual.
    --
    --   El OAM esta en RAM distribuida (lectura asincrona): el barrido es rapido (1 sprite/ciclo).
    -- ========================================================================
    -- linea logica de la linea fisica SIGUIENTE (la que se evalua al final de
    -- esta). En el VBLANK se queda en 239, como cuando el barrido iba al
    -- principio de la linea: si no, los sprites aparcados en Y >= 248 entrarian
    -- en el line buffer y marcarian OVERFLOW justo cuando se suele leer.
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if v_cnt = V_TOTAL - 1 then
                line_y <= (others => '0');
            elsif v_cnt >= V_VISIBLE - 1 then
                line_y <= to_unsigned(239, 8);
            else
                line_y <= ls_nl;
            end if;
        end if;
    end process;

    -- ---- Fase 1: llenar el line buffer en el margen derecho ----
    process (oam_scan, oa_x, oa_y, oa_t, oa_f, line_y, lb_n, h_cnt, rst_n)
        variable n   : integer range 0 to NSPR-1;
        variable d   : unsigned(8 downto 0);
        variable f   : std_logic_vector(7 downto 0);
        variable row : unsigned(2 downto 0);
    begin
        if oam_scan < NSPR then
            n := to_integer(oam_scan);
        else
            n := 0;
        end if;
        f := oa_f(n);
        -- d = line_y - sy ; bit 8 = negativo. En las lineas visibles
        -- line_y <= 239, asi que un sy >= 240 nunca da d >= 0: el filtro de
        -- los sprites ocultos queda implicito.
        d := resize(line_y, 9) - resize(unsigned(oa_y(n)), 9);
        if f(4) = '1' then row := d(3 downto 1); else row := d(2 downto 0); end if;
        if f(7) = '1' then row := not row; end if;
        ev_sx    <= unsigned(std_logic_vector'(f(2) & oa_x(n)));
        ev_scale <= f(4);
        lb_din <= f(3) & oa_t(n) & f(5) & f(6) & f(1 downto 0) & std_logic_vector(row) & oa_x(n)(3 downto 0);
        lb_we <= '0';
        if rst_n = '1' and h_cnt /= SCAN_H and oam_scan < NSPR and lb_n < NSL
           and d(8 downto 4) = 0 and (f(4) = '1' or d(3) = '0') then
            lb_we <= '1';
        end if;
    end process;

    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                lb_n     <= (others => '0');
                oam_scan <= (others => '0');
                lb_ready <= '0';
            elsif h_cnt = SCAN_H then
                lb_n     <= (others => '0');
                oam_scan <= (others => '0');
                lb_ready <= '0';
            elsif oam_scan < NSPR then
                if lb_we = '1' then
                    lb_n <= lb_n + 1;
                end if;
                oam_scan <= oam_scan + 1;
            else
                lb_ready <= '1';
            end if;
        end if;
    end process;

    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if lb_we = '1' then
                lb_x(to_integer(lb_n)) <= ev_sx;
                lb_scale(to_integer(lb_n)) <= ev_scale;
                lb_pay(to_integer(lb_n))               <= lb_din;
                lb_idx(to_integer(lb_n(3 downto 0)))   <= oam_scan;
            end if;
        end if;
    end process;

    -- ---- Opacidad: el patron pedido en el ciclo N llega en N+1. El ultimo
    --   (oam_scan = 47) se guarda en el mismo flanco que activa lb_ready.
    process (clk_pixel)
        variable o : std_logic_vector(7 downto 0);
    begin
        if rising_edge(clk_pixel) then
            op_we   <= lb_we;
            op_slot <= lb_n(3 downto 0);   -- solo se usa con op_we (lb_n < NSL)
            op_fx   <= lb_din(9);
            o := spr_pat_data(15 downto 8) or spr_pat_data(7 downto 0);
            if op_we = '1' then
                for b in 0 to 7 loop
                    if op_fx = '1' then
                        lb_op(to_integer(op_slot))(b) <= o(b);
                    else
                        lb_op(to_integer(op_slot))(b) <= o(7 - b);
                    end if;
                end loop;
            end if;
        end if;
    end process;

    -- ---- Fase 2: elegir el primer sprite OPACO que cubre el pixel ----
    --   Los comparadores dan el indice; el resto de datos sale de RAM16.
    --   lb_hit(i) = el hueco i tiene un pixel opaco en x0_log. Lo usan la
    --   seleccion (aqui) y la colision sprite<->sprite (Fase 23).
    process (x0_spr, lb_x, lb_scale, lb_n, lb_ready, lb_op)
        variable d : unsigned(9 downto 0);
        variable p : unsigned(2 downto 0);
    begin
        for i in 0 to NSL-1 loop
            d := resize(x0_spr, 10) - resize(lb_x(i), 10);
            if lb_scale(i) = '1' then p := d(3 downto 1); else p := d(2 downto 0); end if;
            if lb_ready = '1' and i < to_integer(lb_n) and d(9 downto 4) = 0
               and (lb_scale(i) = '1' or d(3) = '0')
               and lb_op(i)(to_integer(p)) = '1' then
                lb_hit(i) <= '1';
            else
                lb_hit(i) <= '0';
            end if;
        end loop;
    end process;

    process (lb_hit, lb_scale)
    begin
        lb_pick_ok    <= '0';
        lb_pick_scale <= '0';
        lb_sel        <= (others => '0');
        for i in NSL-1 downto 0 loop      -- el menor indice gana
            if lb_hit(i) = '1' then
                lb_pick_ok    <= '1';
                lb_pick_scale <= lb_scale(i);
                lb_sel        <= to_unsigned(i, 4);
            end if;
        end loop;
    end process;

    -- ---- COLISION SPRITE <-> SPRITE (Fase 23) ----
    --   Etapa 1: registrar lb_hit solo en la zona util (lineas 0..479 y
    --            h_cnt 40..679). Fase 26: en el margen derecho el line
    --            buffer ya tiene los sprites de la linea siguiente.
    --   Etapa 2: si hay 2 o mas huecos opacos, tomar los dos de menor hueco
    --            y leer su indice de OAM.
    --   Etapa 3: marcarlos en la mascara del frame.
    --   Al empezar el VBLANK la mascara pasa a sc_out (lectura) y se limpia.
    process (clk_pixel)
        variable h, h2 : unsigned(NSL-1 downto 0);
        variable i1, i2 : integer range 0 to NSL-1;
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                sc_hit_r  <= (others => '0');
                sc_v      <= '0';
                sc_acc    <= (others => '0');
                sc_out    <= (others => '0');
                spr_hit_f <= '0';
            else
                if v_cnt < V_VISIBLE and margen = '0' then
                    sc_hit_r <= lb_hit;
                else
                    sc_hit_r <= (others => '0');
                end if;

                h  := unsigned(sc_hit_r);
                h2 := h and (h - 1);          -- quita el bit mas bajo
                i1 := 0;
                for i in NSL-1 downto 0 loop
                    if h(i) = '1' then i1 := i; end if;
                end loop;
                i2 := 0;
                for i in NSL-1 downto 0 loop
                    if h2(i) = '1' then i2 := i; end if;
                end loop;
                if h2 /= 0 then sc_v <= '1'; else sc_v <= '0'; end if;
                sc_s1 <= lb_idx(i1);
                sc_s2 <= lb_idx(i2);

                if v_cnt = V_VISIBLE and h_cnt = 0 then
                    sc_out <= sc_acc;
                    if unsigned(sc_acc) /= 0 then
                        spr_hit_f <= '1';
                    else
                        spr_hit_f <= '0';
                    end if;
                    sc_acc <= (others => '0');
                elsif sc_v = '1' then
                    sc_acc(to_integer(sc_s1)) <= '1';
                    sc_acc(to_integer(sc_s2)) <= '1';
                end if;
            end if;
        end if;
    end process;
    spr_coll <= sc_out;

    -- ---- IRQ de linea (Fase 23): nivel durante la linea fisica 2*N ----
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            irq_line_r <= unsigned(irq_line);
            if h_cnt = 0 then
                if v_cnt < V_VISIBLE and v_cnt(0) = '0' and
                   v_cnt(9 downto 1) = resize(irq_line_r, 9) then
                    line_match_r <= '1';
                else
                    line_match_r <= '0';
                end if;
            end if;
        end if;
    end process;
    line_match <= line_match_r;
    lb_dout      <= lb_pay(to_integer(lb_sel));
    lb_pick_prio <= lb_dout(10);
    lb_pick_fx   <= lb_dout(9);
    lb_pick_pal  <= lb_dout(19) & lb_dout(8 downto 7);
    lb_pick_x    <= unsigned(lb_dout(3 downto 0));

    -- direccion del patron del sprite: sprite(8 bits) * 8 + fila  (0..2047)
    --   Mientras se llena el line buffer (lb_ready = '0') el banco de patrones
    --   esta libre: se usa para leer la opacidad del sprite evaluado.
    spr_pat_addr <= unsigned(lb_dout(18 downto 11)) & unsigned(lb_dout(6 downto 4)) when lb_ready = '1' else
                    unsigned(lb_din(18 downto 11)) & unsigned(lb_din(6 downto 4));

    -- pixel del sprite (SECUENCIAL, 2 ciclos, alineado con la etapa 2 del fondo):
    --   Etapa A: sx = x0_log - lb_pick_x, extraer bit del patron (spr_pat_data).
    process (clk_pixel)
        variable sx   : unsigned(3 downto 0);
        variable idx  : integer range 0 to 7;
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                spr_active  <= '0';
                spr_pixcode <= (others => '0');
                lb_pick_x_d     <= (others => '0');
                lb_pick_fx_d    <= '0';
                lb_pick_scale_d <= '0';
                lb_pick_ok_d    <= '0';
            else
                -- Paleta: el pixel del sprite se produce en la etapa A (mismo
                -- ciclo que el fondo, N+2). La paleta debe llegar tambien a N+2:
                --   lb_pick_pal (N) -> spr_pal_a (N+1) -> spr_pal_b (N+2).
                spr_pal_a <= lb_pick_pal;
                spr_pal_b <= spr_pal_a;

                -- Retardo de la seleccion para alinearla con spr_pat_data (BSRAM
                -- 1 ciclo de latencia). Evita la linea de 1 px entre sprites.
                lb_pick_x_d     <= lb_pick_x;
                lb_pick_fx_d    <= lb_pick_fx;
                lb_pick_scale_d <= lb_pick_scale;
                lb_pick_ok_d    <= lb_pick_ok;
                x0_log_d        <= x0_log(3 downto 0);

                -- Etapa A: calcular a partir de spr_pat_data (ya alineado)
                spr_active  <= '0';
                spr_pixcode <= (others => '0');
                if lb_pick_ok_d = '1' then
                    sx  := x0_log_d - lb_pick_x_d;
                    if lb_pick_scale_d = '1' then
                        -- 2x: dos pixeles de pantalla por uno de origen (sx/2).
                        idx := to_integer(sx(3 downto 1));
                    else
                        idx := to_integer(sx(2 downto 0));
                    end if;
                    -- FLIP_X: invertir el indice horizontal (7 - idx)
                    if lb_pick_fx_d = '1' then
                        idx := 7 - idx;
                    end if;
                    spr_pixcode <= spr_pat_data(15 - idx) & spr_pat_data(7 - idx);
                    if (spr_pat_data(15 - idx) = '1') or
                       (spr_pat_data(7 - idx) = '1') then
                        spr_active <= '1';
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- paleta del sprite: 2 bits de paleta + 2 bits de color (banco SEPARADO
    -- del fondo). El color 0 (transparente) ya se descarta via spr_active.
    --   spr_pal_b es la paleta alineada a spr_pixcode (etapa A, N+2).
    spl_pal_sel2 <= spr_pal_b;                          -- 8 paletas de sprite
    spr_pal_idx  <= spl_pal_sel2 & spr_pixcode;
    spr_rgb      <= pal_spr(to_integer(unsigned(spr_pal_idx)));

    -- PRIO retrasado para alinear con spr_active (etapa A, N+2)
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            spr_prio1 <= lb_pick_prio;
            spr_prio2 <= spr_prio1;
        end if;
    end process;

    -- ========================================================================
    -- STATUS: VBLANK / OVERFLOW
    --   La colision sprite<->sprite (SPR_HIT, bit 3) no compara pares de
    --   sprites: usa lb_hit, los huecos opacos del pixel actual (Fase 23).
    -- ========================================================================
    -- VBLANK: fuera de la zona visible (v_cnt >= V_VISIBLE)
    --   Registrado (Fase 23): video_bus lo sincroniza para la IRQ de VBLANK y
    --   un comparador combinacional podria dar glitches al cambiar v_cnt.
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if v_cnt >= V_VISIBLE then vblank_f <= '1'; else vblank_f <= '0'; end if;
        end if;
    end process;

    -- ========================================================================
    -- OVERFLOW -- DIAGNOSTICO TEMPORAL
    --   Se activa directamente cuando lb_n alcanza NSL (es decir, el line
    --   buffer se lleno). Deberia ser equivalente y es mas facil de verificar.
    -- ========================================================================
    overflow_now <= '1' when (lb_n >= NSL) else '0';

    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            if rst_n = '0' then
                overflow_f <= '0';
            elsif h_cnt = 0 then
                -- inicio de linea: el flag refleja el estado de la linea anterior
                overflow_f <= overflow_now;
            elsif overflow_now = '1' then
                overflow_f <= '1';
            end if;
        end if;
    end process;

    -- bit7 VBLANK | bit6 OVERFLOW | bit5 SOLID_HIT | bit4 READY | bit3..0 rsv
    --   bit5 = '1' si CUALQUIER sprite colisiona con un tile solido (bit 4 del
    --   atributo) durante el frame. Se actualiza una vez por frame (blanking).
    --   bit3 = SPR_HIT: algun sprite toco a otro en el frame anterior
    --   (Fase 23; la mascara de cuales esta en $D821-$D824).
    status_reg <= vblank_f & overflow_f & solid_hit & init_done & spr_hit_f & "000";
    status_out <= status_reg;

    -- SETUP (Fase 15): ocupado mientras init_done='0' (init de arranque o setup).
    setup_busy <= not init_done;

    -- ========================================================================
    -- COLOR FINAL: 3 capas (margen, fondo, sprite)
    --   El color 0 del FONDO es TRANSPARENTE (modelo NES): donde el tile de
    --   fondo tiene color 0, no se pinta fondo (se ve BG_COLOR o un sprite).
    --
    --   Prioridad:
    --     - margen            -> BG_COLOR
    --     - celda con PRIO (attr bit 7) y color != 0 -> fondo (tapa sprites)
    --     - sprite PRIO=0 activo -> sprite (delante del fondo)
    --     - fondo visible (color != 0) -> fondo
    --     - sprite PRIO=1 activo -> sprite (detras del fondo, en los huecos)
    --     - si nada            -> BG_COLOR
    -- ========================================================================
    -- BG_COLOR es pal_bg(15); el mux elige en 12 bits (RGB444) y la
    -- expansion a 24 bits (nibble duplicado) se hace UNA sola vez al final.
    --   Antes el mux era de 24 bits y expandia spr_rgb dos veces (PRIO 0 y 1)
    --   y el fondo otras dos: ~144 bits de mux. Ahora ~84.
    --   bg_color es la copia en registro de pal_bg(15) (la RAM16 de la paleta
    --   solo tiene un puerto de lectura, el de pal_idx).
    --   PRIO de CELDA (bit 7 del atributo, attr_d1(7)): un pixel opaco de esa
    --   celda gana a cualquier sprite, aunque el sprite tenga PRIO=0.
    rgb12 <= bg_color   when margen2 = '1' else
             pal_rgb    when (attr_d1(7) = '1') and (pixcode /= "00") else
             spr_rgb    when (spr_active = '1') and (spr_prio2 = '0') else
             pal_rgb    when pixcode /= "00" else
             spr_rgb    when spr_active = '1' else
             bg_color;

    -- ========================================================================
    -- FUNDIDO (Fase 24)
    --   ftab: 16 entradas, el valor de salida de cada componente (0-15). Se
    --   recalcula en 16 ciclos cuando fade_in cambia, solo durante el VBLANK
    --   (lineas 480-523): el frame visible nunca mezcla dos niveles.
    --   facc = c * k (k = 15 - N) se acumula sumando k; la division entre 15
    --   con redondeo es exacta para c, k en 0..15: (c*k*17 + 136) >> 8.
    --   A blanco: salida(15-c) = 15 - round(c*k/15).
    -- ========================================================================
    process (clk_pixel)
        variable k : unsigned(3 downto 0);
        variable p : unsigned(11 downto 0);
        variable y : unsigned(3 downto 0);
    begin
        if rising_edge(clk_pixel) then
            fade_s1 <= fade_in;
            fade_s2 <= fade_s1;
            if fbusy = '0' then
                if v_cnt >= V_VISIBLE and v_cnt < V_TOTAL - 1 and fade_s2 /= fade_cur then
                    fade_cur <= fade_s2;
                    fbusy <= '1';
                    fidx  <= (others => '0');
                    facc  <= (others => '0');
                end if;
            else
                k := 15 - unsigned(fade_cur(3 downto 0));
                p := resize(facc, 12) + shift_left(resize(facc, 12), 4) + 136;
                y := p(11 downto 8);
                if fade_cur(4) = '1' then
                    ftab(to_integer(15 - fidx)) <= 15 - y;
                else
                    ftab(to_integer(fidx)) <= y;
                end if;
                facc <= facc + k;
                fidx <= fidx + 1;
                if fidx = 15 then
                    fbusy <= '0';
                end if;
            end if;
        end if;
    end process;

    -- Salida: rgb12 -> registro -> tabla -> registro -> TMDS. Dos ciclos mas
    --   que antes, asi que las sincronias y los contadores que van a hdmi_tx se
    --   retrasan igual. El registro de rgb12 ademas corta el camino que iba del
    --   mux de color hasta el codificador TMDS.
    process (clk_pixel)
    begin
        if rising_edge(clk_pixel) then
            rgb_d <= rgb12;
            rgb_f <= std_logic_vector(ftab(to_integer(unsigned(rgb_d(11 downto 8))))) &
                     std_logic_vector(ftab(to_integer(unsigned(rgb_d(7 downto 4))))) &
                     std_logic_vector(ftab(to_integer(unsigned(rgb_d(3 downto 0)))));
            hs3 <= hs2;  vs3 <= vs2;  de3 <= de2;
            hs4 <= hs3;  vs4 <= vs3;  de4 <= de3;
            h_tx1 <= h_cnt;  h_tx2 <= h_tx1;
            v_tx1 <= v_cnt;  v_tx2 <= v_tx1;
        end if;
    end process;

    rgb24 <= rgb_f(11 downto 8) & rgb_f(11 downto 8) &
             rgb_f(7  downto 4) & rgb_f(7  downto 4) &
             rgb_f(3  downto 0) & rgb_f(3  downto 0);

    -- ========================================================================
    -- TRANSMISOR TMDS
    -- ========================================================================
    hdmi_tx_inst : entity work.hdmi_tx
        generic map (FULL => HDMI_FULL)
        port map (
            clk       => clk_pixel,
            h_cnt     => h_tx2,
            v_cnt     => v_tx2,
            hs        => hs4,
            vs        => vs4,
            de        => de4,
            rgb       => rgb24,
            audio_req => audio_req,
            audio     => audio_in,
            q0        => tq0,
            q1        => tq1,
            q2        => tq2
        );

    hdmi_phy_inst : entity work.hdmi_phy
        port map (
            clk_27    => clk_27,
            clk_pixel => clk_pixel,
            q0 => tq0, q1 => tq1, q2 => tq2,
            tmds_c0_p => tmds_c0_p, tmds_c0_n => tmds_c0_n,
            tmds_c1_p => tmds_c1_p, tmds_c1_n => tmds_c1_n,
            tmds_c2_p => tmds_c2_p, tmds_c2_n => tmds_c2_n,
            tmds_ck_p => tmds_ck_p, tmds_ck_n => tmds_ck_n
        );

end architecture;
