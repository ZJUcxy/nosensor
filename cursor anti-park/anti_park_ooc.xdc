create_clock -period 3.906 -name clk_256m_i [get_ports clk_256m_i]
set_property HD.CLK_SRC BUFGCTRL_X0Y0 [get_ports clk_256m_i]
