# Use the official NGINX base image
FROM nginx:latest

# Create a non-root user and group
RUN addgroup --system nginx && adduser --system --ingroup nginx nginx

# Set proper permissions for NGINX directories
RUN mkdir -p /tmp/client_temp /tmp/proxy_temp_path /tmp/fastcgi_temp /tmp/uwsgi_temp /tmp/scgi_temp /var/run /var/log/nginx \
 && chown -R nginx:nginx /var/cache/nginx /var/run /var/log/nginx /usr/share/nginx/html /tmp/client_temp /tmp/proxy_temp_path /tmp/fastcgi_temp /tmp/uwsgi_temp /tmp/scgi_temp

# Remove the default Nginx configuration file to replace with a custom one
RUN rm /etc/nginx/conf.d/default.conf

# Copy the custom NGINX configuration file into the container
COPY nginxtester/nginx.conf /etc/nginx/nginx.conf

# Set proper permissions on NGINX folders and logs for the non-root user
RUN chmod -R g+w /var/cache/nginx \
 && ln -sf /dev/stdout /var/log/nginx/access.log \
 && ln -sf /dev/stderr /var/log/nginx/error.log

# Switch to the non-root user
USER 101

# Expose the required NGINX port(s)
#EXPOSE 12001 12003 12011 13002 14002 14552 15002 15011 16001 16002 26379 27017 3000 3535 443 5432 6060 6340 6379 7070 7090 7100 7280 80 8008 8079 8080 8091 8188 8190 8443 9000 9001 9005 9006 9080 9090 9091 9879 9979 5001

EXPOSE 2000-65535

# Start NGINX
CMD ["nginx", "-g", "daemon off;"]
