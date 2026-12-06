-- ============================================================================
-- bank_unit.vhd  --  Bancos de PSRAM: ventana y puerto (Fase 25)
-- Mapa de memoria: $C060-$C06F y la ventana $E000-$EFFF
--
--   $C060 BK_WIN_LO (R/W)  banco de la ventana, bits 7:0 (bancos de 4 KB)
--   $C061 BK_WIN_HI (R/W)  bits 1:0 = bits 9:8 del banco (0-1023 -> 4 MB)
--   $C062                  se lee como 0
--   $C063 PS_PTR_LO (R/W)  puntero del puerto, bits 7:0
--   $C064 PS_PTR_MI (R/W)  bits 15:8
--   $C065 PS_PTR_HI (R/W)  bits 21:16 (bits 5:0)
--   $C066 PS_DATA   (R/W)  lee o escribe la PSRAM en PS_PTR y le suma 1
--   $C067 PS_PEEK   (R/W)  lee o escribe en PS_PTR sin moverlo
--   $C068-$C06F            se leen como 0
--
--   Direccion fisica (22 bits, un chip de 4 MB):
--     $0800-$7FFF  -> la misma (la RAM normal = bancos 0-7)
--     $E000-$EFFF  -> BK_WIN * 4096 + (dir AND $0FFF); siempre activa (esa
--                     zona no la usaba nada)
--     $C066/$C067  -> PS_PTR
--   Tras el reset la ventana muestra el banco 8 ($008000, el primero libre)
--   y el puntero vale 0.
--
--   Todo va en el flanco de subida de cpu_clk, el mismo que cambia la
--   direccion del CPU: al terminar un ciclo que toco $C066 el puntero ya vale
--   +1 para el ciclo siguiente. Un ciclo de CPU = un acceso a la PSRAM, sin
--   esperas, igual que la RAM normal.
--   Ojo: una lectura fantasma del 6502 (STA $C066,X, INC $C066...) tambien
--   cuenta como acceso. Usar LDA/STA absolutos.
-- ============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity bank_unit is
    port (
        cpu_clk      : in  std_logic;
        rst_n        : in  std_logic;
        cpu_addr     : in  std_logic_vector(15 downto 0);
        cpu_dout     : in  std_logic_vector(7 downto 0);   -- dato de escritura
        cpu_rw       : in  std_logic;                      -- 1 = lectura
        cpu_data_out : out std_logic_vector(7 downto 0);   -- registros $C060-$C06F
        ps_sel       : out std_logic;                      -- el ciclo va a la PSRAM
        ps_addr      : out std_logic_vector(21 downto 0)   -- direccion fisica
    );
end entity;

architecture rtl of bank_unit is
    constant BANK_RST : std_logic_vector(9 downto 0) := "0000001000";   -- 8
    signal win_bk  : std_logic_vector(9 downto 0) := BANK_RST;
    signal ptr     : unsigned(21 downto 0) := (others => '0');
    signal cs      : std_logic;
    signal port_a  : std_logic;
    signal win_hit : std_logic;
    signal ram_hit : std_logic;
    signal reg     : unsigned(3 downto 0);
    signal dout    : std_logic_vector(7 downto 0);
begin
    cs      <= '1' when cpu_addr(15 downto 4) = x"C06" else '0';
    reg     <= unsigned(cpu_addr(3 downto 0));
    port_a  <= '1' when cpu_addr(15 downto 1) = x"C06" & "011" else '0';  -- $C066/7
    win_hit <= '1' when cpu_addr(15 downto 12) = x"E" else '0';
    ram_hit <= '1' when cpu_addr(15) = '0' and cpu_addr(14 downto 11) /= "0000" else '0';

    ps_sel  <= ram_hit or win_hit or port_a;
    ps_addr <= std_logic_vector(ptr)            when port_a = '1' else
               win_bk & cpu_addr(11 downto 0)   when win_hit = '1' else
               "0000000" & cpu_addr(14 downto 0);

    process (cpu_clk)
    begin
        if rising_edge(cpu_clk) then
            if rst_n = '0' then
                win_bk <= BANK_RST;
                ptr    <= (others => '0');
            elsif cs = '1' then
                if cpu_rw = '0' then
                    case to_integer(reg) is
                        when 0 => win_bk(7 downto 0) <= cpu_dout;
                        when 1 => win_bk(9 downto 8) <= cpu_dout(1 downto 0);
                        when 3 => ptr(7 downto 0)   <= unsigned(cpu_dout);
                        when 4 => ptr(15 downto 8)  <= unsigned(cpu_dout);
                        when 5 => ptr(21 downto 16) <= unsigned(cpu_dout(5 downto 0));
                        when others => null;
                    end case;
                end if;
                if reg = 6 then
                    ptr <= ptr + 1;           -- lectura o escritura de PS_DATA
                end if;
            end if;
        end if;
    end process;

    with to_integer(reg) select dout <=
        win_bk(7 downto 0)                         when 0,
        "000000" & win_bk(9 downto 8)              when 1,
        std_logic_vector(ptr(7 downto 0))          when 3,
        std_logic_vector(ptr(15 downto 8))         when 4,
        "00" & std_logic_vector(ptr(21 downto 16)) when 5,
        x"00"                                      when others;

    -- $C066/$C067 los pone la PSRAM en el bus
    cpu_data_out <= dout when cs = '1' and cpu_rw = '1' and port_a = '0'
                    else (others => 'Z');
end architecture;
