// 单播发现：向指定 IP 发送 PS4/PS5 发现包，打印主机状态、名称、固件版本。
// 用法：discover <主机IP> [ps5]
#include <ChiakiCore.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static volatile int found = 0;

static void on_host(ChiakiDiscoveryHost *host, void *user)
{
	(void)user;
	printf("state=%s name=%s type=%s id=%s firmware=%s request_port=%u app=%s\n",
		chiaki_discovery_host_state_string(host->state),
		host->host_name ? host->host_name : "-",
		host->host_type ? host->host_type : "-",
		host->host_id ? host->host_id : "-",
		host->system_version ? host->system_version : "-",
		host->host_request_port,
		host->running_app_name ? host->running_app_name : "-");
	found = 1;
}

int main(int argc, char **argv)
{
	if(argc < 2)
	{
		fprintf(stderr, "用法: %s <主机IP> [ps5]\n", argv[0]);
		return 2;
	}
	bool ps5 = argc > 2 && strcmp(argv[2], "ps5") == 0;
	chiaki_lib_init();

	ChiakiLog log;
	chiaki_log_init(&log, CHIAKI_LOG_ERROR | CHIAKI_LOG_WARNING, chiaki_log_cb_print, NULL);

	ChiakiDiscovery discovery;
	if(chiaki_discovery_init(&discovery, &log, AF_INET) != CHIAKI_ERR_SUCCESS)
		return 1;

	ChiakiDiscoveryThread thread;
	chiaki_discovery_thread_start(&thread, &discovery, on_host, NULL);

	struct sockaddr_in addr = { 0 };
	addr.sin_family = AF_INET;
	addr.sin_port = htons(ps5 ? CHIAKI_DISCOVERY_PORT_PS5 : CHIAKI_DISCOVERY_PORT_PS4);
	inet_pton(AF_INET, argv[1], &addr.sin_addr);

	ChiakiDiscoveryPacket packet = { 0 };
	packet.cmd = CHIAKI_DISCOVERY_CMD_SRCH;
	packet.protocol_version = ps5 ? CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS5 : CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS4;

	for(int i = 0; i < 5 && !found; i++)
	{
		chiaki_discovery_send(&discovery, &packet, (struct sockaddr *)&addr, sizeof(addr));
		sleep(1);
	}

	chiaki_discovery_thread_stop(&thread);
	chiaki_discovery_fini(&discovery);
	if(!found)
		printf("no response from %s\n", argv[1]);
	return found ? 0 : 1;
}
