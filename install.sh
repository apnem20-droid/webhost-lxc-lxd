#!/bin/bash

# Цвета и стили
RED=$(tput setaf 1)
GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3)
BLUE=$(tput setaf 4)
WHITE=$(tput setaf 7)
RESET=$(tput sgr0)

# Функции для вывода сообщений
Infon() { printf "\033[1;32m$@\033[0m"; }
Info() { Infon "$@\n"; }
Error() { printf "\033[1;31m$@\033[0m\n"; }
log_s() { Info "${GREEN}================================================================================${RESET}"; }
cp_s() { Info "${GREEN}================================${WHITE}WebHost Module${GREEN}===================================${RESET}"; }

# Общие переменные
NGINX_CONF_DIR="/etc/nginx/sites-available"
NGINX_ENABLED_DIR="/etc/nginx/sites-enabled"
PUBLIC_IP=$(echo "hostname -I | awk '{print $1}'")

# Меню выбора
choice=$1
if [ -z "$1" ]; then
  echo "Выберите действие:"
  echo "host) Настроить хост для LXC и nginx (установка пакетов)"
  echo "build) Создать контейнер и настроить веб-сервер"
  tput sgr0
  exit 1
fi

case "$choice" in
  host)
    log_s
    Info "${BLUE}Обновляю систему и устанавливаю необходимые пакеты..."
    sudo apt update > /dev/null 2>&1
    sudo apt upgrade -y > /dev/null 2>&1
    sudo apt install -y lxc lxc-templates bridge-utils proftpd curl nginx > /dev/null 2>&1
    groupadd webhost > /dev/null 2>&1
    sudo sh -c "echo 'DenyGroups webhost' >> /etc/ssh/sshd_config" > /dev/null 2>&1
    service ssh restart > /dev/null 2>&1
    sudo sh -c "echo 'DefaultRoot ~' >> /etc/proftpd/proftpd.conf" > /dev/null 2>&1
    sudo sh -c "echo 'RequireValidShell off' >> /etc/proftpd/proftpd.conf" > /dev/null 2>&1
    service proftpd restart > /dev/null 2>&1
    sudo mkdir -p /srv/ftp > /dev/null 2>&1
    if [ $? -eq 0 ]; then
      Info "${YELLOW}[SUCCESS] Выполнено успешно!"
    else
      Error "${YELLOW}[ERROR] Ошибка при настройке хоста."
      exit 1
    fi
    ;;
  build)
    if [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ]; then
      CONTAINER_NAME=$2
      DOMAIN_NAME=$3
      VERSION_PHP=$4
      WEB_SERVER_TYPE=$5
      WEB_SERVER_TYPE="${WEB_SERVER_TYPE:-apache}"
      
    else
      read -p "${BLUE}Введите имя контейнера (например, mycontainer): " CONTAINER_NAME
      read -p "${BLUE}Введите доменное имя (например, example.com): " DOMAIN_NAME
      read -p "${BLUE}Введите версию PHP (например, 8.2): " VERSION_PHP
      
    fi
    if [ -z "$CONTAINER_NAME" ] || [ -z "$DOMAIN_NAME" ] || [ -z "$VERSION_PHP" ]; then
      Error "Имя контейнера, доменное имя и версия PHP обязательны."
      exit 1
    fi

    # Создаем контейнер
    Info "Создаю контейнер $CONTAINER_NAME..."
    lxc launch ubuntu:24.04 "$CONTAINER_NAME" -p default
    sleep 5

    # Получаем IP контейнера
    CONTAINER_IP=$(lxc list "$CONTAINER_NAME" -c 4 --format csv | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1)
    if [ -z "$CONTAINER_IP" ]; then
      Error "Не удалось получить IP контейнера."
      exit 1
    fi
    Info "IP контейнера: $CONTAINER_IP"

    # Настраиваем сетевое подключение
    Info "Настраиваю сетевое подключение..."
    lxc config device add "$CONTAINER_NAME" eth0 nic nictype=bridged parent=lxdbr0 ipv4.address=$CONTAINER_IP
    lxc restart "$CONTAINER_NAME"
    sleep 5

    # Устанавливаем Apache и PHP внутри контейнера
    Info "Устанавливаю Apache и PHP..."
    lxc exec "$CONTAINER_NAME" -- bash -c "
      apt update && apt upgrade -y
      apt install -y software-properties-common
      sudo add-apt-repository ppa:ondrej/php -y
      apt update
      apt install -y apache2 php$VERSION_PHP libapache2-mod-php$VERSION_PHP php$VERSION_PHP-fpm php$VERSION_PHP-common php$VERSION_PHP-mysql
      systemctl enable apache2
      systemctl start apache2
      mkdir -p /var/www/$DOMAIN_NAME
      chown -R www-data:www-data /var/www/$DOMAIN_NAME
    " > /dev/null 2>&1
    if [ $? -ne 0 ]; then
      Error "Ошибка при установке Apache/PHP."
      exit 1
    fi
    Info "Настраиваю виртуальный хост Apache..."
    
    lxc exec "$CONTAINER_NAME" -- env VERSION_PHP="$VERSION_PHP" bash -c "
      cat > /etc/apache2/sites-available/$DOMAIN_NAME.conf <<EOF
<VirtualHost *:80>
    ServerName $DOMAIN_NAME
    DocumentRoot /var/www/$DOMAIN_NAME
    <Directory /var/www/$DOMAIN_NAME>
        Options -Indexes +FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>
    ErrorLog \${APACHE_LOG_DIR}/$DOMAIN_NAME-error.log
    CustomLog \${APACHE_LOG_DIR}/$DOMAIN_NAME-access.log combined
</VirtualHost>
EOF
      a2ensite $DOMAIN_NAME.conf
      a2enmod php$VERSION_PHP
      systemctl reload apache2
    " > /dev/null 2>&1
    if [ $? -ne 0 ]; then
      Error "Ошибка при настройке виртуального хоста Apache."
      exit 1
    fi

    # Создаем конфигурацию Nginx для проксирования
    Info "Создаю конфигурацию Nginx..."
    NGINX_CONF="$NGINX_CONF_DIR/$DOMAIN_NAME"
    sudo cat > "$NGINX_CONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN_NAME;
    location / {
        proxy_pass http://$CONTAINER_IP:80;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
    sudo ln -sf "$NGINX_CONF" "$NGINX_ENABLED_DIR/$DOMAIN_NAME"
    sudo systemctl reload nginx

    # Настройка проброса папки и FTP
    Info "Настраиваю проброс папки и FTP..."
    HOST_FTP_DIR="/srv/ftp/$CONTAINER_NAME"
    sudo mkdir -p "$HOST_FTP_DIR"
    lxc config device add "$CONTAINER_NAME" ftp disk source="$HOST_FTP_DIR" path="/var/www/$DOMAIN_NAME/"
    lxc restart "$CONTAINER_NAME"
    FTP_USER="${CONTAINER_NAME}_ftp"
    FTP_PASS=$(openssl rand -base64 12)
    sudo useradd -m -d "$HOST_FTP_DIR" -s /usr/sbin/nologin "$FTP_USER"
    echo "$FTP_USER:$FTP_PASS" | sudo chpasswd
    sudo chown -R "$FTP_USER":"$FTP_USER" "$HOST_FTP_DIR"

    # Выводим данные для подключения
    cp_s
    echo -e "FTP пользователь создан:\nЛогин: $FTP_USER\nПароль: $FTP_PASS\nПапка для FTP: $HOST_FTP_DIR\nНастройка завершена! Проверьте доступ к FTP по адресу: $PUBLIC_IP:21\nНастройте DNS-записи для домена $DOMAIN_NAME, чтобы они указывали на ваш сервер."
    log_s
    ;;
  *)
    Error "Некорректный выбор. Используйте 'host' или 'build'."
    exit 1
    ;;
esac
