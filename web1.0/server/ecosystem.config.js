// pm2 常驻配置
//   pm2 start ecosystem.config.js
//   pm2 logs rb-sfu
//   pm2 restart rb-sfu
module.exports = {
  apps: [
    {
      name: 'rb-sfu',
      script: 'server.js',
      cwd: __dirname,
      instances: 1,
      exec_mode: 'fork',
      autorestart: true,
      max_restarts: 20,
      restart_delay: 2000,
      max_memory_restart: '700M',
      env: {
        NODE_ENV: 'production',
        // 部署到有公网 IP 的机器时改成实际 IP，或删掉这一行让脚本 STUN 自动探测
        PUBLIC_IP: '127.0.0.1',
        PORT: '3443',
        RTC_MIN_PORT: '40000',
        RTC_MAX_PORT: '40200',
      },
      out_file: './logs/out.log',
      error_file: './logs/err.log',
      merge_logs: true,
      time: true,
    },
  ],
};
