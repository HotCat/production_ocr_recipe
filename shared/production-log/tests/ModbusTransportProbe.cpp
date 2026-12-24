// Local transport regression probe: no camera, production PLC or register writes.
#include "modbus.h"
#include <iostream>

int main(int argc, char** argv) {
    if (argc != 2) return 2;
    modbus client("127.0.0.1", std::stoi(argv[1]));
    client.modbus_set_timeout(150);
    client.modbus_set_slave_id(3);
    if (!client.modbus_connect()) return 2;
    uint16_t value = 12345;
    const int result = client.modbus_read_holding_registers(0, 1, &value);
    std::cout << "\nstatus=" << result << " error=" << client.err << " value=" << value
              << " connected=" << client.is_connected() << std::endl;
    return 0;
}
