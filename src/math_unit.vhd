-- ============================================================================
-- math_unit.vhd  --  Multiplicador y divisor por hardware (Fase 23)
-- Mapa de memoria: $C050-$C05F
--
--   $C050 A_LO   (R/W)  operando A (16 bits)
--   $C051 A_HI   (R/W)
--   $C052 B_LO   (R/W)  operando B (16 bits)
--   $C053 B_HI   (R/W)
--   $C054 P0     (R)    producto A*B (32 bits), byte 0 (bajo)
--   $C055 P1     (R)      byte 1     (los 16 bits bajos son iguales con o
--   $C056 P2     (R)      byte 2      sin signo)
--   $C057 P3     (R)      byte 3 (alto)
--   $C058 Q_LO   (R)    cociente A/B (16 bits)
--   $C059 Q_HI   (R)
--   $C05A R_LO   (R)    resto A%B (16 bits)
--   $C05B R_HI   (R)
--   $C05C CTRL   (R/W)  bit0 = SIGNED (1 = A y B con signo, complemento a 2)
--                (R)    bit6 = DIV0 (B = 0), bit7 = BUSY (division en curso)
--   $C05D-$C05F         se leen como 0
--
--   PRODUCTO: combinacional (un bloque DSP), valido en cuanto se escribe el
--   ultimo operando.
--   DIVISION: division con resto, 4 bits por ciclo de clk_sys. Empieza de nuevo
--   con cada escritura en A, B o CTRL y termina 5 ciclos de clk_sys despues de
--   la ultima (2,5 ciclos de CPU): una lectura con LDA abs ya la encuentra
--   hecha, no hace falta mirar BUSY.
--   Con signo sigue a C: el cociente se trunca hacia 0 y el resto tiene el
--   signo de A. Dividir por 0 da cociente $FFFF y resto = A (sin signo).
--
--   Una IRQ que use la unidad debe guardar y restaurar A, B y CTRL.
-- ============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity math_unit is
    port (
        clk          : in  std_logic;         -- clk_sys (6,75 MHz)
        rst_n        : in  std_logic;
        cpu_addr     : in  std_logic_vector(15 downto 0);
        cpu_data_in  : in  std_logic_vector(7 downto 0);
        cpu_data_out : out std_logic_vector(7 downto 0);
        cpu_rw       : in  std_logic          -- 1 = lectura, 0 = escritura
    );
end entity;

architecture rtl of math_unit is
    signal cs      : std_logic;
    signal reg     : unsigned(3 downto 0);
    signal a_r     : std_logic_vector(15 downto 0) := (others => '0');
    signal b_r     : std_logic_vector(15 downto 0) := (others => '0');
    signal sgn_r   : std_logic := '0';
    signal prod    : signed(33 downto 0);
    signal p32     : std_logic_vector(31 downto 0);

    signal start   : std_logic := '0';
    signal cnt     : unsigned(2 downto 0) := (others => '0');   -- 4..0
    signal dv_n    : unsigned(15 downto 0) := (others => '0');  -- dividendo (se desplaza)
    signal dv_d    : unsigned(15 downto 0) := (others => '0');  -- divisor
    signal dv_q    : unsigned(15 downto 0) := (others => '0');
    signal dv_r    : unsigned(16 downto 0) := (others => '0');
    signal neg_q   : std_logic := '0';
    signal neg_r   : std_logic := '0';
    signal q_out   : unsigned(15 downto 0);
    signal r_out   : unsigned(15 downto 0);
    signal busy    : std_logic;
    signal div0    : std_logic;
    signal dout    : std_logic_vector(7 downto 0);
begin
    cs  <= '1' when cpu_addr(15 downto 4) = x"C05" else '0';
    reg <= unsigned(cpu_addr(3 downto 0));

    -- registros y division
    process (clk)
        variable r : unsigned(16 downto 0);
        variable n, q : unsigned(15 downto 0);
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                a_r <= (others => '0');
                b_r <= (others => '0');
                sgn_r <= '0';
                start <= '0';
                cnt <= (others => '0');
            else
                start <= '0';
                if cs = '1' and cpu_rw = '0' then
                    case to_integer(reg) is
                        when 0  => a_r(7 downto 0)  <= cpu_data_in; start <= '1';
                        when 1  => a_r(15 downto 8) <= cpu_data_in; start <= '1';
                        when 2  => b_r(7 downto 0)  <= cpu_data_in; start <= '1';
                        when 3  => b_r(15 downto 8) <= cpu_data_in; start <= '1';
                        when 12 => sgn_r <= cpu_data_in(0);         start <= '1';
                        when others => null;
                    end case;
                end if;

                if start = '1' then
                    -- valores absolutos y signos del resultado
                    if sgn_r = '1' and a_r(15) = '1' then
                        dv_n <= unsigned(not a_r) + 1;
                    else
                        dv_n <= unsigned(a_r);
                    end if;
                    if sgn_r = '1' and b_r(15) = '1' then
                        dv_d <= unsigned(not b_r) + 1;
                    else
                        dv_d <= unsigned(b_r);
                    end if;
                    neg_q <= sgn_r and (a_r(15) xor b_r(15));
                    neg_r <= sgn_r and a_r(15);
                    dv_q  <= (others => '0');
                    dv_r  <= (others => '0');
                    cnt   <= to_unsigned(4, 3);
                elsif cnt /= 0 then
                    -- division con resto: 4 bits por ciclo
                    r := dv_r; n := dv_n; q := dv_q;
                    for k in 0 to 3 loop
                        r := r(15 downto 0) & n(15);
                        n := n(14 downto 0) & '0';
                        if r >= ('0' & dv_d) then
                            r := r - ('0' & dv_d);
                            q := q(14 downto 0) & '1';
                        else
                            q := q(14 downto 0) & '0';
                        end if;
                    end loop;
                    dv_r <= r; dv_n <= n; dv_q <= q;
                    cnt  <= cnt - 1;
                end if;
            end if;
        end if;
    end process;

    q_out <= (not dv_q) + 1 when neg_q = '1' else dv_q;
    r_out <= (not dv_r(15 downto 0)) + 1 when neg_r = '1' else dv_r(15 downto 0);
    busy  <= '1' when start = '1' or cnt /= 0 else '0';
    div0  <= '1' when b_r = x"0000" else '0';

    -- producto 17x17 con signo (DSP): con SIGNED=0 se extiende con 0
    prod <= signed((sgn_r and a_r(15)) & a_r) * signed((sgn_r and b_r(15)) & b_r);
    p32  <= std_logic_vector(prod(31 downto 0));

    with to_integer(reg) select dout <=
        a_r(7 downto 0)                  when 0,
        a_r(15 downto 8)                 when 1,
        b_r(7 downto 0)                  when 2,
        b_r(15 downto 8)                 when 3,
        p32(7 downto 0)                  when 4,
        p32(15 downto 8)                 when 5,
        p32(23 downto 16)                when 6,
        p32(31 downto 24)                when 7,
        std_logic_vector(q_out(7 downto 0))  when 8,
        std_logic_vector(q_out(15 downto 8)) when 9,
        std_logic_vector(r_out(7 downto 0))  when 10,
        std_logic_vector(r_out(15 downto 8)) when 11,
        busy & div0 & "00000" & sgn_r    when 12,
        x"00"                            when others;

    cpu_data_out <= dout when (cs = '1' and cpu_rw = '1') else (others => 'Z');
end architecture;
